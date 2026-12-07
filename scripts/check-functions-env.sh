#!/usr/bin/env bash
# Predeploy guard for Cloud Functions (firebase.json functions.predeploy).
#
# Fails the deploy if the dotenv files the Firebase CLI loads for deploys
# would weaken the catalog caller checks
# (docs/specs/catalog-abuse-protection.md), or leave the check mode implicit:
#   - FUNCTIONS_EMULATOR set to anything (it unlocks emulator-only behavior);
#   - FIREBASE_AUTH_EMULATOR_HOST set to anything (unsigned ID tokens);
#   - CALLER_CHECK_MODE set to anything but monitor or enforce (any case,
#     quotes allowed) in any of them, off included;
#   - CALLER_CHECK_MODE not set to monitor or enforce in .env or
#     .env.<project ID>, so every project's mode is an explicit choice.
#
# The CLI loads .env and .env.<project ID> for every deploy, plus
# .env.<alias> when the deploy named an alias. The hook is not told the
# alias, so only .env and .env.<project ID> count as setting the mode; every
# other .env* file except .env.local (emulator only) is still checked for the
# settings above, example files included, to be safe.
#
# The functions read the mode case-insensitively too, so MONITOR means monitor.
#
# It prints file names, key names and the project ID only, never a line or a
# value.
#
# Usage: check-functions-env.sh [functions-dir] [project-id]
#   functions-dir defaults to ../functions; project-id defaults to
#   $GCLOUD_PROJECT, which firebase deploy sets for predeploy hooks. With no
#   project ID only .env counts as setting the mode.
set -euo pipefail

dir="${1:-$(cd "$(dirname "$0")/../functions" && pwd)}"
if [ ! -d "$dir" ]; then
  echo "check-functions-env: functions directory not found" >&2
  exit 2
fi
project="${2:-${GCLOUD_PROJECT:-}}"
if [ -n "$project" ] && ! [[ "$project" =~ ^[a-z0-9][a-z0-9.:-]*$ ]]; then
  echo "check-functions-env: project ID is not valid" >&2
  exit 2
fi

KEY_RE="^[[:space:]]*(export[[:space:]]+)?CALLER_CHECK_MODE[[:space:]]*="
VALID_VALUE_RE="^[[:space:]]*(\"[[:space:]]*(monitor|enforce)[[:space:]]*\"|'[[:space:]]*(monitor|enforce)[[:space:]]*'|(monitor|enforce))[[:space:]]*(#.*)?$"

# Prints how many lines of the file set CALLER_CHECK_MODE (key in any case)
# and how many of those set it, with the exact key, to monitor or enforce.
mode_counts() {
  local total valid
  total=$(grep -Eic "$KEY_RE" "$1" || true)
  valid=$(grep -E "$KEY_RE" "$1" | sed -E 's/^[^=]*=//' | tr '[:upper:]' '[:lower:]' \
    | grep -Ec "$VALID_VALUE_RE" || true)
  echo "$total $valid"
}

status=0
emulator_settings=0
mode_set=0
shopt -s nullglob
for file in "$dir"/.env "$dir"/.env.*; do
  name="$(basename "$file")"
  [ "$name" = ".env.local" ] && continue
  [ -f "$file" ] || continue
  if [ ! -r "$file" ]; then
    echo "check-functions-env: $name is not readable, so it can't be checked" >&2
    status=1
    continue
  fi
  for key in FUNCTIONS_EMULATOR FIREBASE_AUTH_EMULATOR_HOST; do
    if grep -Eiq "^[[:space:]]*(export[[:space:]]+)?${key}[[:space:]]*=" "$file"; then
      echo "check-functions-env: $name sets $key; it must not be deployed" >&2
      status=1
      emulator_settings=1
    fi
  done
  read -r total valid < <(mode_counts "$file")
  if grep -Eiq "^[[:space:]]*(export[[:space:]]+)?CALLER_CHECK_MODE[[:space:]]*=[[:space:]]*[\"']?[[:space:]]*off[[:space:]]*[\"']?[[:space:]]*(#.*)?$" "$file"; then
    echo "check-functions-env: $name sets CALLER_CHECK_MODE to off; it must not be deployed" >&2
    status=1
    emulator_settings=1
  elif [ "$total" -gt "$valid" ]; then
    echo "check-functions-env: $name sets CALLER_CHECK_MODE to something other than monitor or enforce" >&2
    status=1
  fi
  if [ "$valid" -gt 0 ] && { [ "$name" = ".env" ] || { [ -n "$project" ] && [ "$name" = ".env.$project" ]; }; }; then
    mode_set=1
  fi
done

if [ "$mode_set" -eq 0 ]; then
  if [ -n "$project" ]; then
    echo "check-functions-env: CALLER_CHECK_MODE is not set to monitor or enforce in .env or .env.$project" >&2
  else
    echo "check-functions-env: CALLER_CHECK_MODE is not set to monitor or enforce in .env (no project ID given, so .env.<project ID> was not considered)" >&2
  fi
  status=1
fi

if [ "$status" -ne 0 ]; then
  if [ "$emulator_settings" -eq 1 ]; then
    echo "check-functions-env: deploy stopped. Move emulator settings to functions/.env.local (emulator only)." >&2
  else
    echo "check-functions-env: deploy stopped." >&2
  fi
fi
exit "$status"
