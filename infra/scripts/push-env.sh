#!/bin/bash
# Copy the variables of a local .env file into SSM Parameter Store, so the next deploy writes them into BE/.env on
# the API host. Run on a workstation with AWS credentials (e.g. AWS_PROFILE=dfios).
#
#   infra/scripts/push-env.sh path/to/.env           dry run: show what would be written (names only, no values)
#   infra/scripts/push-env.sh path/to/.env --apply   write the parameters
#
# Skipped on purpose:
#   - values Terraform manages (DATABASE_URL, JWT_SECRET_KEY, CORS_ORIGINS, FRONTEND_BASE_URL, ENVIRONMENT,
#     DFIOS_SCHEDULER, M5_*): a local value would break the deployment and be overwritten by the next apply
#   - workstation-only settings (DFIOS_LOCAL_ONLY, DFIOS_ARTIFACTS_DIR, DFIOS_BATCH_EXECUTOR, TRUSTED_PROXIES)
#   - empty values and values containing "${" (python-dotenv would expand them)
# Names containing PASSWORD, SECRET, TOKEN or KEY are stored as SecureString, the others as String.
# Then deploy (infra/scripts/release.sh backend, or the GitHub Deploy workflow) to apply them.
set -euo pipefail

file="${1:-}"
mode="${2:-}"
[ -f "$file" ] || { sed -n '2,15p' "$0"; exit 2; }
path="${SSM_ENV_PATH:-/dfios/prod/env}"

python3 - "$file" <<'PY' | while IFS=$'\t' read -r action key type value; do
import re, sys

SKIP = re.compile(r"^(DATABASE_URL|JWT_SECRET_KEY|CORS_ORIGINS|FRONTEND_BASE_URL|ENVIRONMENT|DFIOS_SCHEDULER|M5_.*"
                  r"|DFIOS_LOCAL_ONLY|DFIOS_ARTIFACTS_DIR|DFIOS_BATCH_EXECUTOR|TRUSTED_PROXIES)$")
SECRET = re.compile(r"PASSWORD|SECRET|TOKEN|KEY")

for raw in open(sys.argv[1], encoding="utf-8"):
    line = raw.strip()
    if not line or line.startswith("#") or "=" not in line:
        continue
    key, value = line.split("=", 1)
    key = key.removeprefix("export ").strip()
    value = value.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
        value = value[1:-1]
    elif " #" in value:
        value = value.split(" #", 1)[0].rstrip()
    if not re.fullmatch(r"[A-Z_][A-Z0-9_]*", key):
        continue
    if SKIP.match(key):
        print(f"skip\t{key}\t-\tmanaged by Terraform or workstation-only")
    elif not value:
        print(f"skip\t{key}\t-\tempty")
    elif "${" in value or "\t" in value or "\n" in value:
        print(f"skip\t{key}\t-\tunsupported characters")
    else:
        print(f"put\t{key}\t{'SecureString' if SECRET.search(key) else 'String'}\t{value}")
PY
  if [ "$action" = "skip" ]; then
    printf '  skip  %-36s (%s)\n' "$key" "$value"
  elif [ "$mode" = "--apply" ]; then
    aws ssm put-parameter --name "$path/$key" --type "$type" --value "$value" --overwrite >/dev/null
    printf '  wrote %-36s %s\n' "$key" "$type"
  else
    printf '  would write %-30s %s\n' "$key" "$type"
  fi
done

[ "$mode" = "--apply" ] || echo "Dry run. Re-run with --apply to write, then deploy."
