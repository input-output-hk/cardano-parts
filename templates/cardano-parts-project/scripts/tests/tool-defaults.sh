#!/usr/bin/env bash
# Run from any directory. No Nix evaluation, signing keys or node required.
set -euo pipefail
cd "$(dirname "$0")/../.."
source scripts/bash-fns.sh

# Synthetic networks keep this test independent of promotions.
unset UNSTABLE UNSTABLE_LIB UNSTABLE_MITHRIL USE_SHELL_BINS CARDANO_CLI
unset CARDANO_DEFAULT_UNSTABLE CARDANO_DEFAULT_UNSTABLE_LIB CARDANO_DEFAULT_UNSTABLE_MITHRIL
export CARDANO_ENV_DEFAULTS='{
  "alpha": {"UNSTABLE": false, "UNSTABLE_LIB": true,  "UNSTABLE_MITHRIL": false, "UNSTABLE_DBSYNC": false},
  "beta":  {"UNSTABLE": true,  "UNSTABLE_LIB": false, "UNSTABLE_MITHRIL": true,  "UNSTABLE_DBSYNC": true}
}'

expect_tools() (
  set_cardano_tools "$1"
  actual="$CARDANO_CLI ${UNSTABLE:-$CARDANO_DEFAULT_UNSTABLE} ${UNSTABLE_LIB:-$CARDANO_DEFAULT_UNSTABLE_LIB} ${UNSTABLE_MITHRIL:-$CARDANO_DEFAULT_UNSTABLE_MITHRIL} $CARDANO_DBSYNC_NG"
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

# Exercise the sourced recipe without touching real node links or state.
(
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  export HOME="$tmp"
  state="$HOME/.local/share/fixture"
  mkdir -p "$state" "$tmp/scripts"
  cp Justfile "$tmp/"
  cp scripts/bash-fns.sh "$tmp/scripts/"
  cd "$tmp"
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
  git init -q
  git remote add origin fixture
  echo 1 > "$state/node-preview.pid"
  echo 1 > "$state/node-preprod.pid"
  CARDANO_ENV_DEFAULTS=$(jq -c '{preview: .beta, preprod: .alpha}' <<< "$CARDANO_ENV_DEFAULTS")

  # Source the network defaults without creating overrides.
  source <(just set-default-cardano-env preview 2>/dev/null)
  [[ ! -v UNSTABLE && ! -v UNSTABLE_LIB && ! -v UNSTABLE_MITHRIL ]]
  [[ $CARDANO_DEFAULT_UNSTABLE == true && $CARDANO_DEFAULT_UNSTABLE_LIB == false && $CARDANO_DEFAULT_UNSTABLE_MITHRIL == true ]]
  [[ $TESTNET_MAGIC == 2 && $(readlink node.socket) == "$state/node-preview.socket" ]]
  select_cardano_binaries
  [[ $CARDANO_CLI == cardano-cli-ng ]]
  expect_tools preprod "cardano-cli false true false false"

  # Overrides matching the old defaults still win on another network.
  export UNSTABLE=true UNSTABLE_LIB=false UNSTABLE_MITHRIL=true
  source <(just set-default-cardano-env preprod 123 2>/dev/null)
  [[ $CARDANO_DEFAULT_UNSTABLE == false && $CARDANO_DEFAULT_UNSTABLE_LIB == true && $CARDANO_DEFAULT_UNSTABLE_MITHRIL == false ]]
  [[ $TESTNET_MAGIC == 123 && $CARDANO_NODE_NETWORK_ID == 123 ]]
  expect_tools preprod "cardano-cli-ng true false true false"
  unset UNSTABLE UNSTABLE_LIB UNSTABLE_MITHRIL
  select_cardano_binaries
  [[ $CARDANO_CLI == cardano-cli ]]
  expect_tools preprod "cardano-cli false true false false"

  if source <(just set-default-cardano-env demo 2>/dev/null); then
    echo "Unexpectedly sourced a missing node" >&2
    exit 1
  fi
  [[ $(readlink node.socket) == "$state/node-preprod.socket" ]]

  # A busy mempool need not drain. Only the requested tx or output matters.
  set_cardano_tools preview
  export PATH="$tmp:$PATH"
  txid=$(printf '%064x' 42)
  cat > cardano-cli-ng <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "latest query tx-mempool tx-exists "*)
    if [[ -f polled ]]; then echo '{"exists":false}'; else echo '{"exists":true}'; fi ;;
  "latest query utxo --tx-in "*" --output-json")
    if [[ -f polled ]]; then printf '{"%s":{}}\n' "$5"; else echo '{}'; fi ;;
  *) exit 1 ;;
esac
EOF
  chmod +x cardano-cli-ng
  sleep() { touch polled; }
  wait-for-tx "$txid" 5 >/dev/null 2>&1
  [[ -f polled ]]
  rm polled
  wait-for-tx "$txid#1" 5 >/dev/null 2>&1
  [[ -f polled ]]
  if CARDANO_CLI=false wait-for-tx "$txid" 1 >/dev/null 2>&1; then
    echo "Mistook a failed query for an absent transaction" >&2
    exit 1
  fi
)

# The helpers should return on the first query using the selected binary.
cardano-cli() { return 1; }
cardano-cli-ng() { echo '{"epoch":7,"numberOfTxs":0}'; }
sleep() { echo "Unexpected retry" >&2; exit 1; }
set_cardano_tools beta
wait-for-tip epoch 7
wait-for-mempool
echo "Tool selection tests passed."
