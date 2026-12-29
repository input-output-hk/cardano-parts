#!/usr/bin/env bash
# The source commands below read the output of the recipe under test.
# shellcheck disable=SC1090
# Run from any directory. No Nix evaluation, signing keys or node required.
set -euo pipefail
cd "$(dirname "$0")/../.."
source scripts/bash-fns.sh

# Synthetic networks keep this test independent of promotions.
unset EXTRA_ENV_MAGIC STABLE_CLI_ENVS
unset UNSTABLE UNSTABLE_LIB UNSTABLE_MITHRIL USE_SHELL_BINS CARDANO_CLI
unset CARDANO_DEFAULT_UNSTABLE CARDANO_DEFAULT_UNSTABLE_LIB CARDANO_DEFAULT_UNSTABLE_MITHRIL
export CARDANO_ENV_DEFAULTS='{
  "alpha": {"magic": 1, "UNSTABLE": false, "UNSTABLE_LIB": true,  "UNSTABLE_MITHRIL": false, "UNSTABLE_DBSYNC": false},
  "beta":  {"magic": 2, "UNSTABLE": true,  "UNSTABLE_LIB": false, "UNSTABLE_MITHRIL": true,  "UNSTABLE_DBSYNC": true}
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
  mkdir "$tmp/scripts/lib"
  cp scripts/lib/cardano-env.nu "$tmp/scripts/lib/"
  cd "$tmp"
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
  git init -q
  git remote add origin fixture
  # Both all-network recipes should discover synthetic networks, too.
  cat > cardano-cli <<'EOF'
#!/usr/bin/env bash
echo "${!#}"
EOF
  chmod +x cardano-cli
  ln -s cardano-cli cardano-cli-ng
  export PATH="$tmp:$PATH"
  # Outside the devShell, one lookup covers both child recipes.
  cat > nix <<'EOF'
#!/usr/bin/env bash
[[ "$*" == "eval --json .#cardano-parts.lib.environmentDefaults" ]] || exit 1
echo eval >> evals
echo "$FIXTURE_DEFAULTS"
EOF
  chmod +x nix
  tips=$(env -u CARDANO_ENV_DEFAULTS FIXTURE_DEFAULTS="$CARDANO_ENV_DEFAULTS" just query-tip-all)
  [[ $(<evals) == eval && $tips == $'Environment: alpha\n1\n\nEnvironment: beta\n2' ]]
  rm nix
  rm cardano-cli cardano-cli-ng
  # Empty PID files exercise cleanup without signalling a process.
  touch "$state/node-alpha.pid" "$state/node-beta.pid"
  just stop-all >/dev/null
  [[ ! -f "$state/node-alpha.pid" && ! -f "$state/node-beta.pid" ]]

  echo 1 > "$state/node-preview.pid"
  echo 1 > "$state/node-preprod.pid"
  CARDANO_ENV_DEFAULTS=$(jq -c '{preview: .beta, preprod: .alpha, offline: .alpha}' <<< "$CARDANO_ENV_DEFAULTS")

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

  if source <(just set-default-cardano-env offline 2>/dev/null); then
    echo "Unexpectedly sourced a missing node" >&2
    exit 1
  fi
  [[ $(readlink node.socket) == "$state/node-preprod.socket" ]]

  # JSON emits exactly the same six strings as Bash, with no shell commands.
  json=$(just set-default-cardano-env preprod 123 --json 2>/dev/null)
  jq -e 'length == 6 and all(to_entries[]; .value == $ENV[.key] and (.value | type == "string"))' <<< "$json" >/dev/null
  for invalid in missing offline; do
    if output=$(just set-default-cardano-env "$invalid" --json 2>/dev/null); then exit 1; fi
    [[ -z $output && $(readlink node.socket) == "$state/node-preprod.socket" ]]
  done

  # shellcheck disable=SC2016
  nu --no-config-file -c '
    use std/assert
    use scripts/lib/cardano-env.nu cardano-network
    $env.UNSTABLE = "false"
    ^just set-default-cardano-env preview --json | from json | load-env
    assert equal $env.CARDANO_DEFAULT_UNSTABLE "true"
    assert equal $env.UNSTABLE "false"
    assert equal $env.TESTNET_MAGIC "2"
    assert equal $env.CARDANO_NODE_NETWORK_ID "2"
    assert equal $env.CARDANO_NODE_SOCKET_PATH ($env.PWD | path join node.socket)
    assert equal (cardano-network preview).magic "2"
    $env.EXTRA_ENV_MAGIC = ({local: "999", preview: 55} | to json -r)
    assert equal (cardano-network local --extras).magic "999"
    assert (cardano-network local --extras).UNSTABLE
    assert equal (cardano-network preview --extras).magic "55"
    assert equal (cardano-network preview).magic "2"
  '

  # A busy mempool need not drain. Only the requested tx or output matters.
  set_cardano_tools preview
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
