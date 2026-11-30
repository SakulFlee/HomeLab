#!/bin/sh
# Run every automated FinTS config in sequence, once per day.
#
# The importer reads configurations from /app/configurations; this container
# mounts the same directory read-only only to discover the config names. The
# depot has no IBAN and therefore no choose_account_automation block, so it is
# excluded by name and stays a manual UI job.
set -eu
exec >> /proc/1/fd/1 2>&1

echo "--- $(date '+%Y-%m-%dT%H:%M:%S%z') FinTS import"
failed=0
found=0

for file in /configs/ing-*.json; do
  [ -e "$file" ] || continue
  name="$(basename "$file")"
  # Manual configs use a leading underscore and never match ing-*.json. The
  # explicit depot skip keeps older installs (ing-depot.json) out of the run.
  [ "$name" = "ing-depot.json" ] && continue
  found=1

  echo "=== $name"
  if body="$(wget -qO- "http://firefly-fints:8080/?automate=true&config=$name")"; then
    if printf '%s' "$body" | grep -q 'Import finished'; then
      echo "OK"
    else
      echo "FAILED: no 'Import finished' in response"
      failed=1
    fi
  else
    echo "FAILED: HTTP request error"
    failed=1
  fi
done

if [ "$found" -eq 0 ]; then
  echo "FAILED: no ing-*.json configurations found"
  exit 1
fi

if [ "$failed" -eq 0 ]; then
  echo "all imports finished"
else
  echo "one or more imports failed"
fi

exit "$failed"
