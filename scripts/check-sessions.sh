#!/usr/bin/env bash
# Each `shiki run` is a separate process, as after a restart of the server.
# For postgres, provide an empty database matching policy() in
# examples/persistent/src/main.shiki and SEKISHO_PG_PASSWORD.
set -euo pipefail
cd "$(dirname "$0")/.."
dialect=${1:-sqlite}
app=examples/persistent
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
case $dialect in
  sqlite) sql() { sqlite3 -batch -bail -init /dev/null "$tmp/app.sqlite3" "$1"; } ;;
  postgres)
    export PGPASSWORD=${SEKISHO_PG_PASSWORD:?set the password of the sekisho role}
    sql() { psql -X -q -A -t -v ON_ERROR_STOP=1 -h 127.0.0.1 -U sekisho -d sekisho -c "$1"; }
    ;;
  *) echo "usage: $0 [sqlite|postgres]" >&2; exit 2 ;;
esac
setup=$(shiki run "$app" --locked -- setup "$dialect")
printf '%s\n' "${setup%%$'\n'*}" > "$tmp/policy.json"
# Fails without changes when the table already exists.
sql "${setup#*$'\n'}"
shiki check "$app" --locked --policy "$tmp/policy.json"
run() { shiki run "$app" --locked --policy "$tmp/policy.json" -- "$@"; }

# Name the check only. The values may contain a cookie.
expect() {
  if [[ $2 != "$3" ]]; then
    echo "$dialect: unexpected result: $1" >&2
    exit 1
  fi
}

mapfile -t cookies < <(run login)
expect 'two logins' 2 "${#cookies[@]}"
expect 'stored sessions' 2 "$(sql 'SELECT count(*) FROM sekisho_sessions')"
expect 'raw cookies are not stored' 0 "$(sql "SELECT count(*) FROM sekisho_sessions
  WHERE digest IN ('${cookies[0]#*=}', '${cookies[1]#*=}')")"
run verify "${cookies[@]}"

# Only the expired row is left. The next logins remove it.
expect 'expired row' 1 "$(sql 'SELECT count(*) FROM sekisho_sessions')"
mapfile -t cookies < <(run login)
expect 'expired row removed at login' 2 "$(sql 'SELECT count(*) FROM sekisho_sessions')"

case $dialect in
  sqlite) sql "CREATE TRIGGER refuse BEFORE INSERT ON sekisho_sessions BEGIN SELECT RAISE(ABORT, 'refused'); END" ;;
  postgres) sql 'ALTER TABLE sekisho_sessions ADD CONSTRAINT refuse CHECK (false) NOT VALID' ;;
esac
run refused "${cookies[0]}"
echo "$dialect sessions OK"
