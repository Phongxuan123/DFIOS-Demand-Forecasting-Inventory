#!/bin/bash
# Release from a workstation (no GitHub needed). Run from anywhere inside the repo, with AWS credentials
# (e.g. AWS_PROFILE=dfios) and an initialised infra/terraform (its outputs give the buckets and the instance).
#
#   infra/scripts/release.sh upload     pack BE/ + infra/ from the working tree (uncommitted changes included,
#                                       git-ignored files excluded) and upload it to s3://<artifacts>/releases/
#   infra/scripts/release.sh backend    upload + run infra/scripts/deploy.sh on the API host through SSM
#   infra/scripts/release.sh frontend   build FE with VITE_API_URL = API URL, sync to the FE bucket
#                                       (+ CloudFront invalidation in domain mode)
#   infra/scripts/release.sh all        backend + frontend
#
# On a fresh stack use "upload" (the first boot picks the bundle up by itself), then "frontend".
set -euo pipefail

ROOT="$(git rev-parse --show-toplevel)"
TF_DIR="$ROOT/infra/terraform"

tf_out() { terraform -chdir="$TF_DIR" output -raw "$1"; }

upload_backend() {
  local bucket key tmp
  bucket="$(tf_out artifacts_bucket)"
  key="$(tf_out release_key)"
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN

  cd "$ROOT"
  # tracked + untracked-but-not-ignored files under BE/ and infra/, skipping tracked files deleted locally
  git ls-files -co --exclude-standard -- BE infra \
    | while IFS= read -r f; do [ -f "$f" ] && printf '%s\n' "$f"; done > "$tmp/files"
  local dirty=""
  git diff --quiet HEAD -- BE infra || dirty="+local-changes"
  echo "$(git rev-parse --short HEAD)$dirty $(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$tmp/RELEASE"
  tar -czf "$tmp/release.tar.gz" -T "$tmp/files" -C "$tmp" RELEASE

  echo "[release] $(wc -l < "$tmp/files") files, $(du -h "$tmp/release.tar.gz" | cut -f1), $(cat "$tmp/RELEASE")"
  aws s3 cp --only-show-errors "$tmp/release.tar.gz" "s3://$bucket/$key"
  echo "[release] uploaded s3://$bucket/$key"
}

deploy_backend() {
  local instance command_id status=""
  instance="$(tf_out api_instance_id)"
  echo "[release] running deploy.sh on $instance"
  command_id="$(aws ssm send-command \
    --instance-ids "$instance" \
    --document-name AWS-RunShellScript \
    --comment "release.sh deploy" \
    --parameters 'commands=["bash /opt/dfios/app/infra/scripts/deploy.sh"],executionTimeout=["900"]' \
    --query Command.CommandId --output text)"
  for _ in $(seq 1 100); do
    sleep 10
    status="$(aws ssm get-command-invocation --command-id "$command_id" --instance-id "$instance" \
      --query Status --output text 2>/dev/null || echo Pending)"
    case "$status" in
      Pending|InProgress|Delayed) printf '.' ;;
      *) break ;;
    esac
  done
  echo
  aws ssm get-command-invocation --command-id "$command_id" --instance-id "$instance" \
    --query '[StandardOutputContent,StandardErrorContent]' --output text
  echo "[release] backend deploy: $status"
  [ "$status" = "Success" ]
}

release_frontend() {
  local api_url bucket cf
  api_url="$(tf_out api_url)"
  bucket="$(tf_out frontend_bucket)"
  cf="$(tf_out cloudfront_distribution_id)"

  cd "$ROOT/FE"
  [ -d node_modules ] || npm ci
  echo "[release] building FE with VITE_API_URL=$api_url"
  rm -rf dist
  VITE_API_URL="$api_url" npm run build

  # hashed bundles first (cached forever, old ones kept for open tabs), then index.html & co (always revalidated)
  aws s3 sync --only-show-errors dist/assets "s3://$bucket/assets" --cache-control "public,max-age=31536000,immutable"
  aws s3 sync --only-show-errors dist "s3://$bucket" --exclude "assets/*" --cache-control "no-cache" --delete
  if [ -n "$cf" ]; then
    aws cloudfront create-invalidation --distribution-id "$cf" --paths "/*" --query Invalidation.Id --output text
  fi
  echo "[release] web UI: $(tf_out app_url)"
}

case "${1:-}" in
  upload)   upload_backend ;;
  backend)  upload_backend; deploy_backend ;;
  frontend) release_frontend ;;
  all)      upload_backend; deploy_backend; release_frontend ;;
  *) sed -n '2,13p' "$0"; exit 2 ;;
esac
