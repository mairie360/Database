#!/usr/bin/env bash
# MAIR-1308: no credential file is tracked. `.env` and `liquibase/liquibase.properties` held the
# default postgres/postgres account; only their `.example` copies, without any value, are committed.
set -u
cd "$(dirname "$0")" || exit 1
failures=0
for file in .env liquibase/liquibase.properties; do
  if [ -n "$(git ls-files -- "$file")" ]; then
    echo "MAIR-1308 $file is tracked: commit $file.example instead"; failures=1
  fi
  if ! git check-ignore -q "$file"; then
    echo "MAIR-1308 $file is not ignored by git"; failures=1
  fi
  if [ ! -f "$file.example" ]; then
    echo "MAIR-1308 $file.example is missing"; failures=1
  elif grep -Eq '^[[:space:]]*(DB_)?(PASSWORD|password)[[:space:]]*=[[:space:]]*[^[:space:]]' "$file.example"; then
    echo "MAIR-1308 $file.example carries a password"; failures=1
  fi
done
exit "$failures"
