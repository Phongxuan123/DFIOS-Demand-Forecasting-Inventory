variable "project" {
  description = "Name prefix for every resource."
  type        = string
  default     = "dfios"
}

variable "environment" {
  description = "Environment name, used in resource names and the SSM parameter path."
  type        = string
  default     = "prod"
}

variable "region" {
  description = "AWS region for everything except the CloudFront certificate."
  type        = string
  default     = "ap-southeast-1"
}

# --- DNS -------------------------------------------------------------------------------------------------------------

variable "domain_name" {
  description = <<-EOT
    Domain whose public hosted zone already exists in Route53 (e.g. dfios.click).
    Empty = IP mode: web UI on the S3 static website endpoint and API on http://<Elastic IP>, both plain HTTP.
  EOT
  type        = string
  default     = ""
}

variable "app_subdomain" {
  description = "Subdomain of the web UI (CloudFront + S3). Empty = the apex domain, with www.<domain> as an alias."
  type        = string
  default     = "app"
}

variable "api_subdomain" {
  description = "Subdomain of the API (EC2 + nginx)."
  type        = string
  default     = "api"
}

variable "letsencrypt_email" {
  description = "Contact e-mail for the Let's Encrypt certificate of the API (required when domain_name is set)."
  type        = string
  default     = ""

  validation {
    condition     = var.domain_name == "" || var.letsencrypt_email != ""
    error_message = "letsencrypt_email is required when domain_name is set."
  }
}

# --- Network ---------------------------------------------------------------------------------------------------------

variable "vpc_cidr" {
  description = "CIDR of the VPC."
  type        = string
  default     = "10.20.0.0/16"
}

# --- Compute ---------------------------------------------------------------------------------------------------------

variable "instance_type" {
  description = "EC2 type running the API and the worker. Move to t3.large if 4 GB RAM is not enough."
  type        = string
  default     = "t3.medium"
}

variable "root_volume_gb" {
  description = "Root EBS volume size (OS, venv, artifacts, M5 CSV)."
  type        = number
  default     = 30
}

variable "swap_gb" {
  description = "Swap file size on the EC2 host."
  type        = number
  default     = 4
}

variable "deploy_source" {
  description = <<-EOT
    Where the EC2 host gets the backend code:
      s3  = code bundle uploaded from a workstation by infra/scripts/release.sh (s3://<artifacts>/releases/current.tar.gz)
      git = git clone/pull of repo_url@repo_branch (CI/CD; the branch must contain infra/)
  EOT
  type        = string
  default     = "s3"

  validation {
    condition     = contains(["s3", "git"], var.deploy_source)
    error_message = "deploy_source must be \"s3\" or \"git\"."
  }
}

variable "enable_scheduler" {
  description = <<-EOT
    Run the saved cron schedules in the worker. Keep false for the replay demo database (dfios_demo_full.dump),
    whose clock is advanced by hand; queued batch jobs run either way.
  EOT
  type        = bool
  default     = false
}

variable "repo_url" {
  description = "Git repository cloned on the EC2 host when deploy_source = \"git\" (public HTTPS URL)."
  type        = string
  default     = "https://github.com/Phongxuan123/DFIOS-Demand-Forecasting-Inventory.git"
}

variable "repo_branch" {
  description = "Branch deployed when deploy_source = \"git\"."
  type        = string
  default     = "main"
}

# --- Database --------------------------------------------------------------------------------------------------------

variable "db_instance_class" {
  description = "RDS instance class."
  type        = string
  default     = "db.t4g.micro"
}

variable "db_apply_immediately" {
  description = "Apply RDS changes (e.g. instance class) right away instead of in the next maintenance window."
  type        = bool
  default     = true
}

variable "db_allocated_storage_gb" {
  description = "RDS storage size (gp3)."
  type        = number
  default     = 20
}

variable "db_engine_version" {
  description = "PostgreSQL major version (the app is developed against 16)."
  type        = string
  default     = "16"
}

variable "db_name" {
  description = "Database name."
  type        = string
  default     = "dfios"
}

variable "app_db_name" {
  description = <<-EOT
    Database the app connects to (DATABASE_URL). Empty = db_name. Set to "dfios_sandbox" after restoring the team's
    dfios_demo_full.dump into a database of that name (changing db_name itself would replace the RDS instance).
  EOT
  type        = string
  default     = ""
}

variable "db_username" {
  description = "Master user name."
  type        = string
  default     = "dfios"
}

variable "db_backup_retention_days" {
  description = "Automated backup retention."
  type        = number
  default     = 7
}

variable "db_deletion_protection" {
  description = "Block terraform destroy on the database. Set to false before tearing the stack down."
  type        = bool
  default     = true
}

# --- CI/CD -----------------------------------------------------------------------------------------------------------

variable "enable_github_deploy" {
  description = "Create the GitHub OIDC provider and the deploy role used by .github/workflows/deploy.yml."
  type        = bool
  default     = false
}

variable "github_repository" {
  description = "owner/name of the GitHub repository allowed to deploy through OIDC."
  type        = string
  default     = "Phongxuan123/DFIOS-Demand-Forecasting-Inventory"
}

variable "github_repository_ids" {
  description = <<-EOT
    Numeric GitHub IDs of the owner and the repository ({ owner = "...", repository = "..." }), from
    https://api.github.com/repos/<owner>/<repo>. GitHub now issues OIDC subjects that embed them
    (repo:<owner>@<owner_id>/<repo>@<repo_id>:ref:...), which also protects against a renamed or recreated repository.
    Null = trust only the legacy subject format without IDs.
  EOT
  type = object({
    owner      = string
    repository = string
  })
  default = null
}

variable "github_deploy_branch" {
  description = "Only workflows running on this branch may assume the deploy role."
  type        = string
  default     = "main"
}

variable "create_github_oidc_provider" {
  description = "Create the GitHub OIDC provider. Set to false if the account already has one."
  type        = bool
  default     = true
}
