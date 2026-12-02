#!/bin/sh
# Run every automated FinTS config in sequence, once per day.
#
# The importer reads configurations from /app/configurations; this container
# mounts the same directory read-only only to discover the config names. The
# depot has no IBAN and therefore no choose_account_automation block, so it is
# excluded by name and stays a manual UI job.
#
# On failure or a 9942 re-authentication prompt, post to the FinTS webhook
# rendered by render-secrets.sh. Only the webhook URL is mounted, not the whole
# notify.env with the ntfy credentials.
set -eu
exec >> /proc/1/fd/1 2>&1

notify() {
  text="$1"
  url="$(cat /run/secrets/firefly-fints/webhook 2>/dev/null || true)"
  if [ -z "$url" ]; then
    echo "WARN: no FinTS webhook configured; not sending notification"
    return 0
  fi
  if ! command -v jq >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
    echo "WARN: jq/curl missing; not sending notification"
    return 0
  fi
  jq -n --arg c "$text" '{content: $c}' \
    | curl -fsS -m 10 -H 'Content-Type: application/json' -d @- "$url" >/dev/null 2>&1 \
    || echo "WARN: webhook post failed"
}

echo "--- $(date '+%Y-%m-%dT%H:%M:%S%z') FinTS import"
failed=0
reauth=0
reasons=""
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
    elif printf '%s' "$body" | grep -qE '9942|erneuern Sie ihre Authentifizierung'; then
      echo "FAILED: re-authentication required (9942)"
      reauth=1
      failed=1
      reasons="${reasons}${name}: re-auth; "
    else
      echo "FAILED: no 'Import finished' in response"
      failed=1
      reasons="${reasons}${name}: no import page; "
    fi
  else
    echo "FAILED: HTTP request error"
    failed=1
    reasons="${reasons}${name}: request error; "
  fi
done

if [ "$found" -eq 0 ]; then
  echo "FAILED: no ing-*.json configurations found"
  notify "Firefly FinTS: no ing-*.json configurations found."
  exit 1
fi

if [ "$failed" -eq 0 ]; then
  echo "all imports finished"
  exit 0
fi

if [ "$reauth" -eq 1 ]; then
  text="Firefly FinTS: re-authentication required. Log in at ing.de, open https://firefly-fints.sakul-flee.de/flush, then update bank_fints_persistence. Details: ${reasons}"
else
  text="Firefly FinTS import failed. Details: ${reasons} Check docker logs firefly-fints-cron and firefly-fints."
fi
echo "$text"
notify "$text"
exit 1
