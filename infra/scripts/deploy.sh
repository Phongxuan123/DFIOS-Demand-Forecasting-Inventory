#!/bin/bash
# Deploy the backend on the DFIOS API host (run as root: first boot, release.sh / GitHub Actions via SSM, or by hand).
#   1. update the code (S3 bundle or git)   2. install Python deps   3. render BE/.env from SSM
#   4. sync artifacts / M5 CSV from S3   5. (re)install systemd units and restart   6. health check
# The body is wrapped in main() so bash has parsed the whole file before the update rewrites it.
set -euo pipefail
export PATH="$PATH:/snap/bin"   # aws-cli is a snap; cloud-init and SSM Run Command omit /snap/bin

main() {
  # shellcheck disable=SC1091
  source /etc/dfios/deploy.conf
  local be="$APP_DIR/BE"

  # one deploy at a time (first-boot setup and a release may overlap)
  exec 9>/run/dfios-deploy.lock
  flock -w 900 9 || { echo "[deploy] ERROR: another deploy is still running"; exit 1; }

  if [ "${DEPLOY_SOURCE:-git}" = "s3" ]; then
    update_from_s3
  else
    update_from_git
  fi

  echo "[deploy] installing Python dependencies"
  sudo -u dfios /opt/dfios/venv/bin/pip install --quiet -r "$be/requirements.txt"

  bash "$APP_DIR/infra/scripts/render-env.sh"

  echo "[deploy] syncing artifacts from s3://$ARTIFACTS_BUCKET"
  mkdir -p "$be/MODEL"
  aws s3 sync --only-show-errors "s3://$ARTIFACTS_BUCKET/artifacts/scripts/" "$be/scripts/"
  aws s3 sync --only-show-errors "s3://$ARTIFACTS_BUCKET/artifacts/MODEL/" "$be/MODEL/"
  aws s3 sync --only-show-errors "s3://$ARTIFACTS_BUCKET/data/m5/" "$DATA_DIR/m5/"
  chown -R dfios:dfios "$be/scripts" "$be/MODEL" "$DATA_DIR"

  if ! (cd "$be" && sudo -u dfios /opt/dfios/venv/bin/python scripts/check_artifacts.py --quick); then
    echo "[deploy] WARNING: artifacts missing or incomplete, upload them to s3://$ARTIFACTS_BUCKET/artifacts/"
  fi

  # Daily unattended security upgrades stay on, but needrestart must not restart the DFIOS services by itself (it would
  # cancel a running clock advance in the middle of a demo); they load updated libraries on the next deploy.
  mkdir -p /etc/needrestart/conf.d
  cat > /etc/needrestart/conf.d/dfios.conf <<'EOF'
# Managed by infra/scripts/deploy.sh: never auto-restart the DFIOS services after package upgrades.
$nrconf{override_rc}->{qr(^dfios-(api|worker)\.service$)} = 0;
EOF

  echo "[deploy] installing systemd units"
  install -m 644 "$APP_DIR/infra/systemd/dfios-api.service" /etc/systemd/system/dfios-api.service
  install -m 644 "$APP_DIR/infra/systemd/dfios-worker.service" /etc/systemd/system/dfios-worker.service
  systemctl daemon-reload
  systemctl enable dfios-api dfios-worker >/dev/null
  systemctl restart dfios-api dfios-worker

  echo "[deploy] waiting for the API"
  local i
  for i in $(seq 1 30); do
    if curl -fsS --max-time 5 http://127.0.0.1:8000/api/health >/dev/null 2>&1; then
      echo "[deploy] API healthy"
      systemctl is-active --quiet dfios-worker || { echo "[deploy] ERROR: worker not running"; exit 1; }
      echo "[deploy] done"
      return
    fi
    sleep 3
  done
  echo "[deploy] ERROR: API not healthy after 90 s"
  journalctl -u dfios-api -n 50 --no-pager
  exit 1
}

update_from_git() {
  echo "[deploy] updating $APP_DIR to origin/$REPO_BRANCH"
  sudo -u dfios git -C "$APP_DIR" fetch --prune origin "$REPO_BRANCH"
  sudo -u dfios git -C "$APP_DIR" reset --hard "origin/$REPO_BRANCH"
  echo "[deploy] commit $(sudo -u dfios git -C "$APP_DIR" rev-parse --short HEAD)"
}

# Replace the code with s3://$ARTIFACTS_BUCKET/$RELEASE_KEY (uploaded by infra/scripts/release.sh). Files that are
# not part of the bundle are deleted, except the ones that live only on the server: BE/.env, BE/MODEL/ and the
# artifacts synced into BE/scripts/.
update_from_s3() {
  local tmp
  tmp="$(mktemp -d)"
  echo "[deploy] fetching s3://$ARTIFACTS_BUCKET/$RELEASE_KEY"
  aws s3 cp --only-show-errors --region "$AWS_REGION" "s3://$ARTIFACTS_BUCKET/$RELEASE_KEY" "$tmp/release.tar.gz"
  mkdir -p "$tmp/src"
  tar -xzf "$tmp/release.tar.gz" -C "$tmp/src"
  rsync -a --delete \
    --filter='P /BE/.env' \
    --filter='P /BE/MODEL/' \
    --filter='P /BE/scripts/*.parquet' \
    --filter='P /BE/scripts/*.csv' \
    --filter='P /BE/scripts/*.npz' \
    --filter='P __pycache__/' \
    "$tmp/src/" "$APP_DIR/"
  chown -R dfios:dfios "$APP_DIR"
  [ -f "$tmp/src/RELEASE" ] && echo "[deploy] release: $(cat "$tmp/src/RELEASE")"
  rm -rf "$tmp"
}

main "$@"
