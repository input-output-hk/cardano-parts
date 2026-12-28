#!/usr/bin/env bash
# Run from any directory. No Nix evaluation, signing keys or node required.
set -euo pipefail
cd "$(dirname "$0")/../.."
source scripts/bash-fns.sh

# Synthetic networks keep this test independent of promotions.
unset UNSTABLE UNSTABLE_LIB UNSTABLE_MITHRIL USE_SHELL_BINS CARDANO_CLI
export CARDANO_ENV_DEFAULTS='{
  "alpha": {"UNSTABLE": false, "UNSTABLE_LIB": true,  "UNSTABLE_MITHRIL": false, "UNSTABLE_DBSYNC": false},
  "beta":  {"UNSTABLE": true,  "UNSTABLE_LIB": false, "UNSTABLE_MITHRIL": true,  "UNSTABLE_DBSYNC": true}
}'

expect_tools() (
  set_cardano_tools "$1"
  actual="$CARDANO_CLI $UNSTABLE $UNSTABLE_LIB $UNSTABLE_MITHRIL $CARDANO_DBSYNC_NG"
  if [[ "$actual" != "$2" ]]; then
    echo "$1 expected '$2', got '$actual'" >&2
    exit 1
  fi
)

expect_tools alpha "cardano-cli false true false false"
expect_tools beta "cardano-cli-ng true false true true"
UNSTABLE=false expect_tools beta "cardano-cli false false true true"
UNSTABLE=true UNSTABLE_LIB=false expect_tools alpha "cardano-cli-ng true false false false"
USE_SHELL_BINS=true UNSTABLE_MITHRIL=false expect_tools beta "cardano-cli true false false true"
if set_cardano_tools unknown 2>/dev/null; then
  echo "Unexpectedly accepted an unknown network" >&2
  exit 1
fi

# A stale override from the previous row would give both networks the same CLI.
just show-tool-defaults | awk '
  $1 == "alpha" && $2 == "cardano-cli" { a = 1 }
  $1 == "beta" && $2 == "cardano-cli-ng" { b = 1 }
  END { exit !(a && b) }
'

# The helpers should return on the first query using the selected binary.
cardano-cli() { return 1; }
cardano-cli-ng() { echo '{"epoch":7,"numberOfTxs":0}'; }
sleep() { echo "Unexpected retry" >&2; exit 1; }
set_cardano_tools beta
wait-for-tip epoch 7
wait-for-mempool
echo "Tool selection tests passed."
