#!/bin/bash
# One-time (idempotent) provisioning of the DFIOS API host, run as root by cloud-init.
# Installs system packages, swap, venv, nginx and the systemd units, deploys the app, then requests the
# Let's Encrypt certificate once api.<domain> resolves to this host.
# Config: /etc/dfios/deploy.conf (written by the EC2 user data).
set -euo pipefail
export PATH="$PATH:/snap/bin"   # aws-cli is a snap; cloud-init and SSM Run Command omit /snap/bin

main() {
  # shellcheck disable=SC1091
  source /etc/dfios/deploy.conf
  local script_dir
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

  setup_swap
  install_packages
  setup_venv
  setup_nginx "$script_dir"
  # On first boot the secrets / artifacts are usually not uploaded yet, so the API may not be healthy: keep going
  # (HTTPS still gets set up) and deploy again once they are in place.
  bash "$script_dir/deploy.sh" || echo "[setup] WARNING: first deploy failed, see above; re-run deploy.sh later"
  request_certificate
  echo "[setup] done"
}

setup_swap() {
  if swapon --show | grep -q /swapfile; then
    return
  fi
  echo "[setup] creating ${SWAP_GB}G swap"
  fallocate -l "${SWAP_GB}G" /swapfile
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
  sysctl -w vm.swappiness=10
  echo 'vm.swappiness=10' > /etc/sysctl.d/99-dfios.conf
}

install_packages() {
  echo "[setup] installing packages"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get install -y \
    python3.12 python3.12-venv python3-pip \
    nginx certbot python3-certbot-nginx \
    postgresql-client-16 \
    curl jq unzip rsync ca-certificates
  if ! command -v aws >/dev/null 2>&1; then
    snap install aws-cli --classic
  fi
}

setup_venv() {
  if [ ! -x /opt/dfios/venv/bin/python ]; then
    echo "[setup] creating venv"
    sudo -u dfios python3.12 -m venv /opt/dfios/venv
    sudo -u dfios /opt/dfios/venv/bin/pip install --upgrade pip
  fi
  mkdir -p "$DATA_DIR/m5"
  chown -R dfios:dfios "$DATA_DIR"
}

setup_nginx() {
  local script_dir="$1"
  # IP mode (no domain): catch-all server name, plain HTTP on the Elastic IP
  local server_name="${API_FQDN:-_}"
  echo "[setup] configuring nginx for $server_name"
  # certbot rewrites this file to add the HTTPS server block, so never overwrite it once a certificate exists
  if [ -z "$API_FQDN" ] || [ ! -d "/etc/letsencrypt/live/$API_FQDN" ]; then
    sed "s/__API_FQDN__/$server_name/g" "$script_dir/../nginx/dfios-api.conf" > /etc/nginx/sites-available/dfios-api
  fi
  ln -sf /etc/nginx/sites-available/dfios-api /etc/nginx/sites-enabled/dfios-api
  rm -f /etc/nginx/sites-enabled/default
  nginx -t
  systemctl enable --now nginx
  systemctl reload nginx
}

# Waits until http://api.<domain>/.dfios-ping reaches this nginx (DNS + Elastic IP in place), then runs certbot once,
# so failed attempts never burn the Let's Encrypt rate limit.
request_certificate() {
  if [ -z "$API_FQDN" ]; then
    echo "[setup] IP mode (no domain): HTTPS skipped, the API is served on http://<Elastic IP>/api/"
    return
  fi
  if [ -d "/etc/letsencrypt/live/$API_FQDN" ]; then
    echo "[setup] certificate for $API_FQDN already present"
    return
  fi
  echo "[setup] waiting for http://$API_FQDN to reach this host"
  local i
  for i in $(seq 1 60); do
    if curl -fsS --max-time 5 "http://$API_FQDN/.dfios-ping" 2>/dev/null | grep -q dfios-ok; then
      certbot --nginx -d "$API_FQDN" --non-interactive --agree-tos -m "$LETSENCRYPT_EMAIL" --redirect
      systemctl reload nginx
      echo "[setup] HTTPS enabled for $API_FQDN"
      return
    fi
    sleep 20
  done
  echo "[setup] WARNING: $API_FQDN did not reach this host within 20 minutes; HTTPS not configured."
  echo "[setup] Re-run later: sudo certbot --nginx -d $API_FQDN -m $LETSENCRYPT_EMAIL --agree-tos --redirect"
}

main "$@"
