#!/bin/sh
# Prints the version after checking build.sh and the .plg agree (and the tag, when run for a tag).
set -e
V=$(sed -n 's/^VERSION="\(.*\)"$/\1/p' build.sh)
P=$(sed -n 's/.*<!ENTITY version *"\([^"]*\)">.*/\1/p' pool-backup.plg)
if [ -z "$V" ] || [ "$V" != "$P" ]; then
  echo "::error::build.sh VERSION ($V) and pool-backup.plg version ($P) differ" >&2
  exit 1
fi
if [ "${GITHUB_REF_TYPE:-}" = tag ] && [ "$GITHUB_REF_NAME" != "v$V" ]; then
  echo "::error::tag $GITHUB_REF_NAME does not match version v$V" >&2; exit 1
fi
echo "$V"
