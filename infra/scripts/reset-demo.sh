#!/bin/bash
# Reset the demo to day 0: restore the team's dump into a fresh copy of the app database on RDS.
# Run as root on the API host:  sudo bash /opt/dfios/app/infra/scripts/reset-demo.sh
#
#   1. download s3://<artifacts>/$DUMP_KEY            4. create the database again and pg_restore the dump
#   2. stop dfios-api / dfios-worker, save `users`     5. re-add users that the dump does not have (by email)
#   3. rename the current database to <db>_prev        6. start the services, drop <db>_prev (KEEP_PREVIOUS=1 keeps it)
# On the first load (database not created yet) steps 2, 3 and 5 are skipped.
#
# The DB password only travels through environment variables (PGPASSWORD), never on a command line.
set -euo pipefail
export PATH="$PATH:/snap/bin"

DUMP_KEY="${DUMP_KEY:-dumps/dfios_demo_full.dump}"
KEEP_PREVIOUS="${KEEP_PREVIOUS:-0}"

main() {
  # shellcheck disable=SC1091
  source /etc/dfios/deploy.conf
  local work
  work="$(mktemp -d)"
  # expanded now: the EXIT trap runs after main() returns, when the local variable is gone
  # shellcheck disable=SC2064
  trap "rm -rf '$work'" EXIT

  # PGHOST, PGPORT, PGUSER, PGPASSWORD, PGSSLMODE and DB from DATABASE_URL in BE/.env
  eval "$(/opt/dfios/venv/bin/python - <<'PY'
import shlex
from urllib.parse import unquote, urlparse
from dotenv import dotenv_values
u = urlparse(dotenv_values("/opt/dfios/app/BE/.env")["DATABASE_URL"].replace("+psycopg2", ""))
values = {"PGHOST": u.hostname, "PGPORT": str(u.port or 5432), "PGUSER": unquote(u.username),
          "PGPASSWORD": unquote(u.password), "PGSSLMODE": "require", "DB": u.path.lstrip("/")}
for k, v in values.items():
    print(f"export {k}={shlex.quote(v)}")
PY
)"
  local prev="${DB}_prev"
  echo "[reset] database $DB on $PGHOST"

  echo "[reset] downloading s3://$ARTIFACTS_BUCKET/$DUMP_KEY"
  aws s3 cp --only-show-errors --region "$AWS_REGION" "s3://$ARTIFACTS_BUCKET/$DUMP_KEY" "$work/demo.dump"

  echo "[reset] stopping dfios-api and dfios-worker"
  systemctl stop dfios-api dfios-worker

  local exists=0
  if psql -d postgres -tAc "select 1 from pg_database where datname = '$DB'" | grep -q 1; then exists=1; fi

  if [ "$exists" = "1" ]; then
    echo "[reset] saving users"
    psql -d "$DB" -v ON_ERROR_STOP=1 -qc "\copy (select * from users) to '$work/users.csv' csv header"

    echo "[reset] renaming $DB -> $prev"
    psql -d postgres -v ON_ERROR_STOP=1 -q <<SQL
drop database if exists "$prev";
select pg_terminate_backend(pid) from pg_stat_activity where datname = '$DB' and pid <> pg_backend_pid();
alter database "$DB" rename to "$prev";
SQL
  else
    echo "[reset] $DB does not exist yet: first load"
  fi
  psql -d postgres -v ON_ERROR_STOP=1 -qc "create database \"$DB\" template template0"

  echo "[reset] restoring the dump (a few minutes)"
  local start=$SECONDS
  if ! pg_restore --no-owner --no-privileges -j 2 -d "$DB" "$work/demo.dump"; then
    echo "[reset] ERROR: pg_restore failed."
    if [ "$exists" = "1" ]; then
      echo "  Roll back with: psql -d postgres -c 'drop database \"$DB\"' -c 'alter database \"$prev\" rename to \"$DB\"'"
      echo "  then: systemctl start dfios-api dfios-worker"
    fi
    exit 1
  fi
  echo "[reset] restored in $((SECONDS - start)) s"

  if [ "$exists" = "1" ]; then
    echo "[reset] re-adding users created after the dump"
    psql -d "$DB" -v ON_ERROR_STOP=1 -q <<SQL
create temp table saved_users (like users including defaults);
\copy saved_users from '$work/users.csv' csv header
\pset tuples_only on
select 'adding: ' || coalesce(string_agg(email, ', '), '(none)') from saved_users s
 where not exists (select 1 from users u where u.email = s.email);
insert into users select s.* from saved_users s where not exists (select 1 from users u where u.email = s.email);
SQL
  fi

  echo "[reset] starting services"
  systemctl start dfios-api dfios-worker
  local i
  for i in $(seq 1 30); do
    curl -fsS --max-time 5 http://127.0.0.1:8000/api/health >/dev/null 2>&1 && break
    sleep 3
  done
  curl -fsS --max-time 5 http://127.0.0.1:8000/api/health >/dev/null || { echo "[reset] ERROR: API not healthy"; exit 1; }
  echo "[reset] API healthy"

  if [ "$exists" = "1" ]; then
    if [ "$KEEP_PREVIOUS" = "1" ]; then
      echo "[reset] previous state kept as $prev"
    else
      psql -d postgres -qc "drop database if exists \"$prev\""
      echo "[reset] dropped $prev"
    fi
  fi
  psql -d "$DB" -tAc "select 'CA_1 clock: ' || \"current_date\" from sim_clock where store_id = 'CA_1'"
  echo "[reset] done"
}

main "$@"
