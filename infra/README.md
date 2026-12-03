# DFIOS on AWS

Infrastructure as code (Terraform) and deployment tooling for running DFIOS on AWS without containers.
The backend API and the batch worker run as systemd services on a single EC2 host, the web UI is a static build
served from S3, and PostgreSQL runs on Amazon RDS.

## Architecture

```
                  ┌──────────────────────────── VPC 10.20.0.0/16 (2 AZs, no NAT gateway) ────────────────────────────┐
 Browser ──HTTP(S)──► Web UI: S3 static website (IP mode) or CloudFront + private S3 (domain mode)
    │                                                                                                              │
    └──HTTP(S)──► Elastic IP ─► EC2 t3.medium, Ubuntu 24.04 (public subnet, same AZ as RDS)                         │
                                 nginx :80/:443 ─► uvicorn 127.0.0.1:8000      systemd: dfios-api                  │
                                                   python -m app.worker        systemd: dfios-worker               │
                                 BE/.env   ◄── SSM Parameter Store /dfios/prod/env/*                               │
                                 artifacts ◄── S3 (private): artifacts/, data/m5/, releases/, dumps/               │
                                     │ 5432/TLS                                                                    │
                                     ▼                                                                             │
                                 RDS PostgreSQL 16, db.t4g.medium (private subnet, reachable from the API host only)│
                  └──────────────────────────────────────────────────────────────────────────────────────────────────┘
```

Design notes:

- **No Docker, no orchestration.** Three processes (API, worker, nginx) do not justify ECS/EKS; systemd restarts
  them on failure and at boot.
- **One API process.** The SSE event bus and the result cache live in memory, so uvicorn must not run with several
  workers. The batch worker can be scaled out: jobs are claimed with `FOR UPDATE SKIP LOCKED` and the scheduler
  holds a PostgreSQL advisory lock.
- **The API is not proxied through CloudFront.** CloudFront waits at most 60 s for an origin, while clock advances,
  J5 refits and pipeline runs take minutes. nginx allows 600 s and does not buffer SSE.
- **No SSH.** Shell access and remote commands go through AWS Systems Manager (Session Manager / Run Command).
- **Secrets stay out of git and out of GitHub.** Runtime configuration is stored in SSM Parameter Store and rendered
  into `BE/.env` on each deploy; GitHub Actions authenticates to AWS with OIDC.

## Repository layout

| Path | Purpose |
|---|---|
| `terraform/` | VPC, subnets, security groups, EC2 + Elastic IP, RDS, S3 buckets, SSM parameters, IAM, optional CloudFront/ACM/Route 53, optional GitHub OIDC deploy role |
| `scripts/server-setup.sh` | First-boot provisioning (run by cloud-init): swap, packages, Python venv, nginx, first deploy, Let's Encrypt certificate |
| `scripts/deploy.sh` | Every deploy, on the host: fetch the code bundle, `pip install`, render `BE/.env`, sync artifacts, install units, restart, health check |
| `scripts/render-env.sh` | Renders `BE/.env` from the SSM parameters under `/dfios/prod/env/` |
| `scripts/release.sh` | **Workstation** deploy without GitHub: packs the working tree to S3 and runs `deploy.sh` via SSM; builds and uploads the web UI |
| `scripts/reset-demo.sh` | Restores the demo database to day 0 from the team dump |
| `systemd/` | `dfios-api.service`, `dfios-worker.service` |
| `nginx/dfios-api.conf` | Reverse proxy for `/api/` |
| `../.github/workflows/deploy.yml` | Continuous deployment after CI passes on `main` |

## Modes

| | **IP mode** (`domain_name = ""`, default) | **Domain mode** |
|---|---|---|
| Web UI | `http://<frontend-bucket>.s3-website-<region>.amazonaws.com` (public bucket) | `https://<domain>` and `https://www.<domain>` with `app_subdomain = ""`, otherwise `https://<app_subdomain>.<domain>` (CloudFront, private bucket, ACM certificate) |
| API | `http://<elastic-ip>/api/v1` | `https://api.<domain>/api/v1` (Let's Encrypt, auto-renewed) |
| Transport security | **None.** For evaluation only; do not use real passwords | TLS end to end |

### Switching from IP mode to domain mode

1. Make sure a public hosted zone for the domain exists in Route 53.
2. Set `domain_name` and `letsencrypt_email` in `terraform.tfvars`, then `terraform apply`. This creates CloudFront,
   the certificates and DNS records, makes the web bucket private, and updates `CORS_ORIGINS` / `FRONTEND_BASE_URL`.
3. On the host (it is not recreated, so its deploy configuration still holds the IP-mode values):
   ```bash
   sudo sed -i 's/^API_FQDN=.*/API_FQDN=api.<domain>/; s/^LETSENCRYPT_EMAIL=.*/LETSENCRYPT_EMAIL=<email>/' /etc/dfios/deploy.conf
   sudo bash /opt/dfios/app/infra/scripts/server-setup.sh
   ```
4. Update the GitHub variables `VITE_API_URL` and `CLOUDFRONT_DISTRIBUTION_ID` from `terraform output github_variables`
   and run the Deploy workflow.

---

## 1. Prerequisites

- **AWS credentials** able to create VPC, EC2, RDS, S3, SSM, IAM (roles, instance profiles, OIDC providers) and, in
  domain mode, CloudFront, ACM and Route 53. Use an IAM Identity Center user with `AdministratorAccess`, never the
  root user. Examples below assume a CLI profile: `export AWS_PROFILE=dfios`.
- **Tools:** Terraform >= 1.10, AWS CLI v2 with the Session Manager plugin, Node.js >= 20.19 (web build), Git.
- **Data:** the scientific artifacts listed in `BE/scripts/artifacts_manifest.json`, and either the M5 CSV files or
  the team dump `dfios_demo_full.dump`. These are distributed privately and must never be committed (Kaggle terms).

## 2. Terraform state bucket (once per account)

```bash
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
aws s3api create-bucket --bucket dfios-tfstate-$ACCOUNT_ID --region ap-southeast-1 \
  --create-bucket-configuration LocationConstraint=ap-southeast-1
aws s3api put-bucket-versioning --bucket dfios-tfstate-$ACCOUNT_ID --versioning-configuration Status=Enabled
aws s3api put-public-access-block --bucket dfios-tfstate-$ACCOUNT_ID --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
aws s3api put-bucket-encryption --bucket dfios-tfstate-$ACCOUNT_ID \
  --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
```

The state contains the database password and the JWT secret. Keep this bucket private.

## 3. Provision the infrastructure

```bash
cd infra/terraform
cp backend.hcl.example backend.hcl            # set <ACCOUNT_ID>
cp terraform.tfvars.example terraform.tfvars  # review the options
terraform init -backend-config=backend.hcl
terraform plan -out tfplan                    # review before applying
terraform apply tfplan                        # ~10 min, RDS takes longest
rm tfplan                                     # plan files contain secrets in clear text
terraform output
```

`terraform.tfvars`, `backend.hcl`, state and plan files are git-ignored.

Key variables (see `variables.tf` for all of them):

| Variable | Default | Notes |
|---|---|---|
| `domain_name` / `letsencrypt_email` | `""` | Empty selects IP mode |
| `app_subdomain` / `api_subdomain` | `app` / `api` | Web UI and API host names; `app_subdomain = ""` puts the web UI on the apex domain plus `www` |
| `instance_type` | `t3.medium` | API host |
| `db_instance_class` | `db.t4g.micro` | Use `db.t4g.medium` for the full demo database: with 1 GB of RAM the 2.6 GB database does not fit in memory and clock advances are 6-9x slower |
| `app_db_name` | `""` (= `db_name`) | Database the app connects to, e.g. `dfios_sandbox` for the team dump |
| `deploy_source` | `s3` | `s3`: code bundles uploaded by `release.sh` or CI. `git`: the host clones `repo_url@repo_branch` |
| `enable_scheduler` | `false` | Cron schedules in the worker; keep off for the replay demo database |
| `enable_github_deploy` | `false` | GitHub OIDC provider + deploy role (section 7) |
| `create_github_oidc_provider` | `true` | `false` if the account already has the GitHub OIDC provider |
| `github_repository_ids` | `null` | `{ owner, repository }` numeric IDs from `https://api.github.com/repos/<owner>/<repo>`; GitHub OIDC subjects now embed them, so set them or the deploy role cannot be assumed |
| `db_deletion_protection` | `true` | Set `false` before `terraform destroy` |

After `apply`, the host waits for a code bundle in `s3://<artifacts-bucket>/releases/current.tar.gz` (up to 60 min),
then provisions itself. Upload one with `infra/scripts/release.sh upload` (section 6). Progress:

```bash
aws ssm start-session --target $(terraform output -raw api_instance_id)
sudo tail -f /var/log/dfios-setup.log
```

## 4. Runtime configuration (SSM Parameter Store)

Every parameter under `/dfios/prod/env/` becomes one line of `BE/.env` on the next deploy.

- **Managed by Terraform:** `DATABASE_URL`, `JWT_SECRET_KEY` (both `SecureString`, generated), `ENVIRONMENT`,
  `FRONTEND_BASE_URL`, `CORS_ORIGINS`, `DFIOS_SCHEDULER`, `M5_SALES_CSV_PATH`, `M5_CALENDAR_CSV_PATH`.
- **Created by hand** (never in Terraform state or git), only when needed:
  ```bash
  P=/dfios/prod/env
  for k in ADMIN_PASSWORD MANAGER_PASSWORD VIEWER_PASSWORD PLANNER_PASSWORD SMTP_PASSWORD; do
    read -rsp "$k: " v; echo
    aws ssm put-parameter --name "$P/$k" --type SecureString --value "$v" --overwrite
  done
  aws ssm put-parameter --name "$P/SMTP_USER"         --type String --value "<smtp user>"  --overwrite
  aws ssm put-parameter --name "$P/EMAILS_FROM_EMAIL" --type String --value "<sender>"     --overwrite
  ```
  The `*_PASSWORD` values are only used by `scripts/load_users.py` when it creates the default accounts; a restored
  dump keeps its own users. Without SMTP settings, e-mails are logged instead of sent.

Values must not contain `${`: python-dotenv expands it even inside quotes, so `render-env.sh` rejects such values
rather than silently altering them.

## 5. Artifacts and data

```bash
B=$(terraform -chdir=infra/terraform output -raw artifacts_bucket)
aws s3 sync <artifacts>/BE/scripts/ s3://$B/artifacts/scripts/
aws s3 sync <artifacts>/BE/MODEL/   s3://$B/artifacts/MODEL/
aws s3 cp dfios_demo_full.dump      s3://$B/dumps/dfios_demo_full.dump   # team dump, or:
aws s3 cp sales_train_evaluation.csv s3://$B/data/m5/                    # raw M5 data for bootstrap.py
aws s3 cp calendar.csv               s3://$B/data/m5/
```

On each deploy, `deploy.sh` syncs `artifacts/scripts/` → `BE/scripts/`, `artifacts/MODEL/` → `BE/MODEL/` and
`data/m5/` → `/opt/dfios/data/m5/`, then runs `check_artifacts.py --quick` (a warning, not a failure, if incomplete).

### Loading the database

Run on the host (`aws ssm start-session --target <instance-id>`). Choose one:

- **Team dump** (full replay year, recommended): restore it into the database named by `app_db_name`
  (`dfios_sandbox`). `reset-demo.sh` creates the database if it does not exist and restores the dump:
  ```bash
  sudo bash /opt/dfios/app/infra/scripts/reset-demo.sh
  ```
- **From the artifacts** (28 demo days). `--i-know` is required because the database is not on localhost:
  ```bash
  sudo -u dfios bash -c 'cd /opt/dfios/app/BE && /opt/dfios/venv/bin/python scripts/bootstrap.py --i-know'
  ```

## 6. Deploying from a workstation

Works without GitHub access. The bundle contains `BE/` and `infra/` from the working tree, including uncommitted
changes; git-ignored files (`.env`, artifacts, Terraform state) are never included.

```bash
export AWS_PROFILE=dfios
infra/scripts/release.sh upload     # first boot only: the new host picks the bundle up by itself
infra/scripts/release.sh backend    # upload + run deploy.sh on the host via SSM
infra/scripts/release.sh frontend   # build with VITE_API_URL = API URL, upload to the web bucket
infra/scripts/release.sh all        # backend + frontend
```

`deploy.sh` reads the whole script before replacing the code, so a change to `deploy.sh` itself takes effect on the
following deploy.

## 7. Continuous deployment (GitHub Actions)

```
push / pull request ─► CI (ci.yml): ruff + pytest, oxlint + vitest + build
push to main, CI green ─► Deploy (deploy.yml)
    backend:  pack BE/ + infra/ of the tested commit ─► s3://<artifacts>/releases/<sha>.tar.gz (+ current.tar.gz)
              ─► SSM Run Command: deploy.sh on the host ─► smoke test GET /api/health
    frontend: npm ci + build (VITE_API_URL) ─► sync to the web bucket (+ CloudFront invalidation in domain mode)
```

Setup:

1. Set `enable_github_deploy = true` and `github_repository_ids`, then `terraform apply`. This creates the GitHub OIDC provider and the role
   `dfios-prod-github-deploy`, which trusts only workflows of `github_repository` running on `refs/heads/main` and can
   only write to the web bucket and `releases/`, invalidate CloudFront, and run commands on the API host.
2. Create the **repository variables** (Settings → Secrets and variables → Actions → *Variables*, not *Secrets*) from
   `terraform output github_variables`: `AWS_REGION`, `AWS_DEPLOY_ROLE_ARN`, `ARTIFACTS_BUCKET`, `FRONTEND_BUCKET`,
   `API_INSTANCE_ID`, `VITE_API_URL`, and `CLOUDFRONT_DISTRIBUTION_ID` in domain mode. No secrets are required.
3. Merge `deploy.yml` into `main`; `workflow_run` triggers only exist for workflows on the default branch.

Behaviour:

- Every push to `main` whose CI run succeeds is deployed. Pull requests and forks never deploy. While
  `AWS_DEPLOY_ROLE_ARN` is unset, the workflow is skipped.
- **Redeploy / roll back:** Actions → Deploy → *Run workflow* on `main`; leave *sha* empty for the latest `main`, or
  enter an older commit (it must already contain `infra/`). Every deployed bundle is kept as `releases/<sha>.tar.gz`.
- **Approval gate (optional):** the repository owner creates an environment `production` with required reviewers;
  then add `environment: production` to both jobs and change the OIDC `sub` condition in `github.tf` to
  `repo:<owner>/<repo>:environment:production`.
- **Branch protection is recommended:** anyone who can push to `main` effectively deploys code that runs on the host.
- If the EC2 instance is replaced, update `API_INSTANCE_ID`.

## 8. Operations

| Task | Command |
|---|---|
| Shell on the host | `aws ssm start-session --target <instance-id>` |
| Logs | `journalctl -u dfios-api -f`, `journalctl -u dfios-worker -f`, `/var/log/dfios-setup.log` |
| Restart | `sudo systemctl restart dfios-api dfios-worker` |
| Health | `curl http://<elastic-ip>/api/health` (or `https://api.<domain>/api/health`) |
| Reset the demo to day 0 | `sudo bash /opt/dfios/app/infra/scripts/reset-demo.sh` (~2 min; keeps users created after the dump; `KEEP_PREVIOUS=1` keeps the old database as `<db>_prev`) |
| Stop when idle | `aws ec2 stop-instances --instance-ids <id>`; `aws rds stop-db-instance --db-instance-identifier dfios-prod` |
| Start again | `aws rds start-db-instance --db-instance-identifier dfios-prod`, wait for `available`, then `aws ec2 start-instances --instance-ids <id>` |
| Resize | change `instance_type` / `db_instance_class`, `terraform apply` (a few minutes of downtime) |
| Certificate renewal (domain mode) | automatic via `certbot.timer`; test with `sudo certbot renew --dry-run` |

Notes:

- A stopped RDS instance is started again by AWS after 7 days. Automated backups are kept for 7 days
  (point-in-time restore).
- Unattended security upgrades stay enabled, but `deploy.sh` configures needrestart never to restart `dfios-api` /
  `dfios-worker` on its own, so a running clock advance is never interrupted. The services load patched libraries on
  the next deploy or restart.
- A worker restart marks jobs that were running as `failed`; they never stay stuck in `running`.

## 9. Teardown

```bash
cd infra/terraform
# 1. allow deleting the database
echo 'db_deletion_protection = false' >> terraform.tfvars && terraform apply
# 2. empty the buckets (Terraform does not delete non-empty buckets; the artifacts bucket is versioned,
#    so use the console "Empty" action or delete all object versions)
aws s3 rm s3://$(terraform output -raw frontend_bucket) --recursive
# 3.
terraform destroy
```

RDS keeps a final snapshot `dfios-prod-final`; delete it manually if it is no longer needed. The state bucket
`dfios-tfstate-<account>` is not managed by Terraform and stays.
