#!/bin/bash
# Write BE/.env from every SSM parameter under $SSM_ENV_PATH (one KEY='value' line per parameter, decrypted).
# Values are single-quoted so python-dotenv keeps '#', spaces and quotes. python-dotenv still expands ${VAR} even in
# single quotes and has no escape for it, so a value containing '${' is rejected instead of being silently altered.
set -euo pipefail
export PATH="$PATH:/snap/bin"   # aws-cli is a snap; cloud-init and SSM Run Command omit /snap/bin

main() {
  # shellcheck disable=SC1091
  source /etc/dfios/deploy.conf
  local target="$APP_DIR/BE/.env"
  local tmp
  tmp="$(mktemp)"

  echo "[env] rendering $target from $SSM_ENV_PATH"
  aws ssm get-parameters-by-path \
    --region "$AWS_REGION" \
    --path "$SSM_ENV_PATH/" \
    --recursive \
    --with-decryption \
    --output json \
  | python3 -c '
import json, sys
params = json.load(sys.stdin)["Parameters"]
if not params:
    sys.exit("no parameters found")
for p in sorted(params, key=lambda p: p["Name"]):
    key = p["Name"].rsplit("/", 1)[-1]
    if "${" in p["Value"]:
        sys.exit(f"{key}: value must not contain the characters dollar + open brace (python-dotenv expands them)")
    value = p["Value"].replace("\\", "\\\\").replace("\x27", "\\\x27")
    print(f"{key}=\x27{value}\x27")
' > "$tmp"

  install -m 600 -o dfios -g dfios "$tmp" "$target"
  rm -f "$tmp"
  echo "[env] $(wc -l < "$target") variables written"
}

main "$@"
