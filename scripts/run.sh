#!/bin/zsh
# Builds a debug app and opens it with its own data directory, so that development never touches
# the real one. HyperDM's and the browsers' folders are redirected too; put fixtures there to try the import.
# Clipboard watching, notifications, and the login item are off unless
# MACDM_DISABLE_SYSTEM_HOOKS=0 is set.
set -euo pipefail
cd "${0:A:h}/.."
data=${MACDM_DATA_DIR:-$PWD/build/dev-data}
hyperdm=${MACDM_HYPERDM_DIR:-$PWD/build/dev-hyperdm}
browsers=${MACDM_BROWSER_DIR:-$PWD/build/dev-browsers}
mkdir -p "$data" "$hyperdm" "$browsers"
app=$(scripts/build.sh | tail -1)
open -n --env MACDM_DATA_DIR="$data" --env MACDM_HYPERDM_DIR="$hyperdm" --env MACDM_BROWSER_DIR="$browsers" \
    --env MACDM_DISABLE_SYSTEM_HOOKS="${MACDM_DISABLE_SYSTEM_HOOKS:-1}" "$app"
print "Opened $app with data in $data"
