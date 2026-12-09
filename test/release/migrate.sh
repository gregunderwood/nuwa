#!/bin/sh
# Usage: migrate run | revert. A stand-in for an app's migration tool, recording what it applied in a migrations table.
set -eu

query() {
  psql -v ON_ERROR_STOP=1 -q -t -A "$@"
}

run_pending_migrations() {
  for up_file in /migrations/*.up.sql; do
    name=$(basename "$up_file" .up.sql)
    [ -z "$(query -c "SELECT 1 FROM migrations WHERE name = '$name'")" ] || continue
    query -1 -f "$up_file" -c "INSERT INTO migrations (name) VALUES ('$name')"
    echo "applied $name"
  done
}

revert_newest_migration() {
  name=$(query -c 'SELECT name FROM migrations ORDER BY id DESC LIMIT 1')
  query -1 -f "/migrations/$name.down.sql" -c "DELETE FROM migrations WHERE name = '$name'"
  echo "reverted $name"
}

query -c 'CREATE TABLE IF NOT EXISTS migrations (id serial PRIMARY KEY, name text NOT NULL)'
case "${1:?run or revert}" in
  run) run_pending_migrations ;;
  revert) revert_newest_migration ;;
esac
