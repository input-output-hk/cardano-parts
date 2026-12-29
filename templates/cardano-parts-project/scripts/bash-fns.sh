# shellcheck disable=SC2148
#
# Various bash helper fns which aren't used enough to move to just recipes.

# The dev shell caches the pinned defaults. Standalone recipes load them once.
load_cardano_defaults() {
  if [[ -z "${CARDANO_ENV_DEFAULTS:-}" ]]; then
    CARDANO_ENV_DEFAULTS=$(nix eval --json .#cardano-parts.lib.environmentDefaults) || return 1
    export CARDANO_ENV_DEFAULTS
  fi
}

# Load in the caller first so nested just invocations inherit the cache.
cardano_networks() {
  jq -er 'keys[]' <<< "$CARDANO_ENV_DEFAULTS"
}

use_cardano_ng() {
  [[ ${UNSTABLE:-${CARDANO_DEFAULT_UNSTABLE:-false}} == true && ${USE_SHELL_BINS:-} != true ]]
}

select_cardano_binaries() {
  CARDANO_BIN_SUFFIX=""
  if use_cardano_ng; then
    CARDANO_BIN_SUFFIX=-ng
  fi
  CARDANO_CLI="cardano-cli$CARDANO_BIN_SUFFIX"
}

# A named network replaces sourced defaults. Only the operator sets UNSTABLE*.
set_cardano_tools() {
  local defaults
  load_cardano_defaults || return 1
  defaults=$(jq -er --arg network "$1" '
    if has($network) then .[$network]
    else error("Unknown environment \($network). Supported: \(keys | join(", "))") end
    | if (.magic | type) != "number" then
        error("Missing network magic for \($network). Update cardano-parts and reload the devShell.")
      else . end
    | [.magic, .UNSTABLE, .UNSTABLE_LIB, .UNSTABLE_MITHRIL, .UNSTABLE_DBSYNC]
    | if all(.[1:][]; type == "boolean") then @tsv else error("Missing tool defaults for " + $network) end
  ' <<< "$CARDANO_ENV_DEFAULTS") || return 1
  # Only show-tool-defaults reads the DB Sync selection. It is fixed by Nix.
  # shellcheck disable=SC2034
  read -r CARDANO_DEFAULT_MAGIC CARDANO_DEFAULT_UNSTABLE CARDANO_DEFAULT_UNSTABLE_LIB CARDANO_DEFAULT_UNSTABLE_MITHRIL CARDANO_DBSYNC_NG <<< "$defaults"
  export CARDANO_DEFAULT_UNSTABLE CARDANO_DEFAULT_UNSTABLE_LIB CARDANO_DEFAULT_UNSTABLE_MITHRIL
  select_cardano_binaries
}

# The cli era command group for era typed work: tx bodies and signatures.
# These have to match the node era and `latest` still aliases conway, so
# export ERA_CMD to the node era where it is newer. Same variable the
# cardano-parts nix jobs take. Queries stay on latest, they take no era typed
# input and the prototype cli era groups are only partially populated.
era-cmd() {
  if [ "${ERA_CMD:-}" = "dijkstra" ]; then
    echo "dijkstra"
  else
    echo "latest"
  fi
}

# A handy transaction submission function with mempool monitoring.
# CARDANO_NODE_{NETWORK_ID,SOCKET_PATH}, TESTNET_MAGIC should already be exported.
submit() (
  set -euo pipefail
  TX_SIGNED="$1"
  ERA=$(era-cmd)

  TXID=$(cardano-cli "$ERA" transaction txid --tx-file "$TX_SIGNED" | jq -re .txhash)

  echo "Submitting $TX_SIGNED with txid $TXID..."
  cardano-cli "$ERA" transaction submit --tx-file "$TX_SIGNED"

  EXISTS="true"
  while [ "$EXISTS" = "true" ]; do
    EXISTS=$(cardano-cli latest query tx-mempool tx-exists "$TXID" | jq -re .exists || true)
    if [ "$EXISTS" = "true" ]; then
      echo "The transaction still exists in the mempool, sleeping 5s: $TXID"
    else
      echo "The transaction has been removed from the mempool."
    fi
    sleep 5
  done
  echo "Transaction $TX_SIGNED with txid $TXID submitted successfully."
  echo
)

foreach-pair() (
  set -euo pipefail

  [ -n "${DEBUG:-}" ] && set -x

  if [ "$#" -ne 3 ]; then
    echo "Usage:"
    echo "  foreach-pair \$STRING_LIST_1 \$STRING_LIST_2 \$STRING_CMD"
    echo
    echo "Where:"
    echo "  \$STRING_CMD has \$i and \$j embedded as iters from the two lists"
    echo
    echo "Example:"
    echo "  foreach-pair \"\$(just ssh-list name "preview1.*")\" \"\$(just ssh-list region "preview1.*")\" 'just aws-ec2-status \$i \$j'"
    exit 1
  fi

  local l1="$1"
  local l2="$2"
  local cmd="$3"

  read -r -a l1 <<< "$l1"
  read -r -a l2 <<< "$l2"

  if [[ ${#l1[@]} -ne ${#l2[@]} ]]; then
    echo "Error: Lists are not the same length." >&2
    exit 1
  fi

  local length=${#l1[@]}

  for ((n = 0; n < length; n++)); do
    # shellcheck disable=SC2034
    local i="${l1[n]}"
    # shellcheck disable=SC2034
    local j="${l2[n]}"

    eval "$cmd" || true
  done
)

return-utxo() (
  set -euo pipefail

  [ -n "${DEBUG:-}" ] && set -x
  SIGNING_TX_ARGS=()
  ERA=$(era-cmd)

  if [ "$#" -ne 4 ] && [ "$#" -ne 5 ]; then
    # shellcheck disable=SC2016
    echo "$0"' $ENV $SEND_ADDR $UTXO $PAYMENT_SKEY [$STAKE_SKEY]'
    echo
    echo "  ENV          -- The environment to be used"
    echo "  SEND_ADDR    -- The send to address"
    echo "  UTXO         -- The UTXO including index in \$UTXO#IDX format"
    echo "  PAYMENT_SKEY -- The path to the payment secret key"
    echo "  [STAKE_SKEY] -- The path to the stake secret key [Optional]"
    exit 1
  else
    # Read file contents rather than saving the path in case it is a streamed
    # file input redirection from a decryption output.
    ENV="$1"
    SEND_ADDR="$2"
    UTXO="$3"
    PAYMENT_SKEY=$(< "$4")
    if [ "$#" -eq 5 ]; then
      STAKE_SKEY=$(< "$5")
    fi
  fi

  just set-default-cardano-env "$ENV"
  echo

  PROMPT() {
    echo
    read -p "Does this look correct? [y/N] " -n 1 -r
    echo
    if ! [[ $REPLY =~ ^[Yy]$ ]]; then
      echo "Aborting the fund transfer."
      exit 1
    fi
    echo
  }

  TS=$(date -u +%y-%m-%d_%H-%M-%S)
  BASENAME="tx-fund-transfer-$ENV-$TS"

  PAYMENT_VKEY=$(cardano-cli latest key verification-key --signing-key-file <(echo -n "$PAYMENT_SKEY") --verification-key-file /dev/stdout)

  if [ "$#" -eq 5 ]; then
    STAKE_VKEY=$(cardano-cli latest key verification-key --signing-key-file <(echo -n "$STAKE_SKEY") --verification-key-file /dev/stdout)

    SIGNING_TX_ARGS+=(
      "--signing-key-file" "<(echo -n \"\$STAKE_SKEY\")"
    )
  fi

  SOURCE_ADDR=$(
    if [ "$#" -eq 4 ]; then
      cardano-cli latest address build \
        --payment-verification-key-file <(echo -n "$PAYMENT_VKEY") 2> /dev/null
    else
      cardano-cli latest address build \
        --payment-verification-key-file <(echo -n "$PAYMENT_VKEY") \
        --stake-verification-key-file <(echo -n "$STAKE_VKEY") 2> /dev/null \
      || { \
        STAKE_VKEY_FROM_EXT=$(cardano-cli latest key non-extended-key --extended-verification-key-file <(echo -n "$STAKE_VKEY") --verification-key-file /dev/stdout)

        cardano-cli latest address build \
          --payment-verification-key-file <(echo -n "$PAYMENT_VKEY") \
          --stake-verification-key-file <(echo -n "$STAKE_VKEY_FROM_EXT")
        }
    fi
  )

  echo "For environment $ENV, the source address of $SOURCE_ADDR contains the following lovelace only UTxOs:"
  cardano-cli latest query utxo --address "$SOURCE_ADDR" | jq 'to_entries | map(select(.value.value | length == 1)) | sort_by(.value.value.lovelace) | from_entries'
  PROMPT

  echo "For environment $ENV, the send to address of $SEND_ADDR contains the following lovelace only UTxOs:"
  cardano-cli latest query utxo --address "$SEND_ADDR" | jq 'to_entries | map(select(.value.value | length == 1)) | sort_by(.value.value.lovelace) | from_entries'
  PROMPT

  echo "The provided UTXO has an ID and value of:"
  SELECTED_UTXO=$(
    cardano-cli latest query utxo \
      --address "$SOURCE_ADDR" \
      --testnet-magic "$TESTNET_MAGIC" \
    | jq -e -r --arg selectedUtxo "$UTXO" 'to_entries[]
      |
        select(.key == $selectedUtxo)
          | {"txin": .key, "address": .value.address, "amount": .value.value.lovelace}'
  )

  TXIN=$(jq -r .txin <<< "$SELECTED_UTXO")
  TXIN_VALUE=$(jq -r .amount <<< "$SELECTED_UTXO")
  echo "  UTXO: $TXIN"
  echo "  Value: $TXIN_VALUE"
  echo
  echo "Assembling transaction with details of:"
  echo "  Send to address: $SEND_ADDR"
  echo "  From address: $SOURCE_ADDR"
  echo "  Send amount: $TXIN_VALUE lovelace"
  echo "  Fee amount: 0.2 ADA"
  echo "  Funding UTxO: $TXIN"
  echo "  Funding UTxO value: $TXIN_VALUE lovelace"
  PROMPT

  cardano-cli "$ERA" transaction build-raw \
    --tx-in "$TXIN" \
    --tx-out "$SEND_ADDR+$((TXIN_VALUE - 200000))" \
    --fee 200000 \
    --out-file "$BASENAME.raw"

  # shellcheck disable=2116
  SIGNING_CMD=$(echo "cardano-cli $ERA transaction sign \
    --tx-body-file \"\$BASENAME.raw\" \
    --signing-key-file <(echo -n \"\$PAYMENT_SKEY\") \
    ${SIGNING_TX_ARGS[*]} \
    --testnet-magic \"\$TESTNET_MAGIC\" \
    --out-file \$BASENAME.signed"
  )
  eval "$SIGNING_CMD"

  echo
  echo "The transaction has been prepared and signed:"
  cardano-cli debug transaction view --tx-file "$BASENAME.signed"
  echo
  echo "If you answer affirmative to the next prompt this transaction will be submitted to the network!"
  PROMPT

  submit "$BASENAME.signed"
)

# A handy faucet submission function with mempool monitoring, usable on custom networks.
# CARDANO_NODE_{NETWORK_ID,SOCKET_PATH}, TESTNET_MAGIC should already be exported.
faucet() (
  SEND_ADDR="$1"
  RICH_ADDR="$2"
  RICH_SKEY_PATH="$3"
  LOVELACE="$4"
  ERA=$(era-cmd)

  UTXOS=$(cardano-cli query utxo --address "$RICH_ADDR")
  UTXO=$(jq -r 'to_entries | max_by(.value.value.lovelace) | { (.key): .value }' <<< "$UTXOS")
  UTXO_TX=$(jq -r 'keys[0]' <<< "$UTXO")

  cardano-cli "$ERA" transaction build \
    --tx-in "$UTXO_TX" \
    --tx-out "$SEND_ADDR+$LOVELACE" \
    --change-address "$RICH_ADDR" \
    --testnet-magic "$TESTNET_MAGIC" \
    --out-file faucet.txbody

  cardano-cli "$ERA" transaction sign \
    --tx-body-file faucet.txbody \
    --signing-key-file "$RICH_SKEY_PATH" \
    --testnet-magic "$TESTNET_MAGIC" \
    --out-file faucet.txsigned

  submit faucet.txsigned
)

run-node-faketime() (
  set -x
  if [ "${USE_SHELL_BINS:-}" = "true" ]; then
    CMD=$(alias cardano-node | cut -d"'" -f2)
  elif use_cardano_ng; then
    CMD="cardano-node-ng"
  else
    CMD="cardano-node"
  fi

  if [ -n "${DEBUG:-}" ]; then
    echo "Node command: $CMD"
    "$CMD" --version

    if [ -n "${FAKETIME_FLAKE:-}" ]; then
      echo "Using faketime from nixpkgs pin: $FAKETIME_FLAKE"
    fi
  fi

  # If the spec carries a libfaketime rate suffix (' xN'), add '-f' so
  # faketime skips its 'date -d' pre-validation pass. date doesn't
  # understand the rate token and fails the whole spec; '-f' hands the
  # string verbatim to libfaketime's native parser, which does.
  # Also force TZ=UTC for that invocation: libfaketime's strptime path
  # would otherwise interpret bare 'YYYY-MM-DD HH:MM:SS' as local time,
  # silently shifting the start anchor on non-UTC hosts. Harmless for
  # the '+0 xN' relative case so we gate both on the same condition.
  FAKETIME_PRE_ARGS=()
  FAKETIME_ENV_PREFIX=()
  case "$1" in
    *" x"*)
      FAKETIME_PRE_ARGS+=("-f")
      FAKETIME_ENV_PREFIX+=("env" "TZ=UTC")
      ;;
  esac

  ARGS=(
    "${FAKETIME_PRE_ARGS[@]}"
    "$1" "$CMD" "run"
    "--config" "$DATA_DIR/node-config.json"
    "--database-path" "$DATA_DIR/db"
    "--topology" "$DATA_DIR/topology.json"
    "+RTS" "-N2" "-A16m" "-qg" "-qb" "-M3584M" "-RTS"
    "--socket-path" "$DATA_DIR/node.socket"
    "--host-addr" "0.0.0.0"
    "--port" "3001"
    # If adding the single pool below so bulk bls keys can be used, 2 pools
    # need to be removed from the bulk creds: the bootstrap plus the backbone
    # pool that is loaded by single key options.
    "--bulk-credentials-file" "$GENESIS_DIR/bulk.creds.all.json"
    # To test with EB certification during spin up
    # "--shelley-operational-certificate" "workbench/custom/groups/leios1/deploy/leios1-bp-a-1.opcert"
    # "--shelley-vrf-key" "workbench/custom/groups/leios1/deploy/leios1-bp-a-1-vrf.skey"
    # "--shelley-kes-key" "workbench/custom/groups/leios1/deploy/leios1-bp-a-1-kes.skey"
    # "--shelley-bls-key" "$GENESIS_DIR/bls-bulk.json"
  )

  # If an older glibc is needed, obtain it from the correct nixpkgs.
  # To do so, set FAKETIME_FLAKE in the caller, example:
  #
  # export FAKETIME_FLAKE="github:nixos/nixpkgs/nixos-23.05"
  #
  if [ -n "${FAKETIME_FLAKE:-}" ]; then
    "${FAKETIME_ENV_PREFIX[@]}" nix run "$FAKETIME_FLAKE"#libfaketime -- \
      "${ARGS[@]}" \
    | tee -a "$DATA_DIR"/node.log
  else
    "${FAKETIME_ENV_PREFIX[@]}" faketime \
      "${ARGS[@]}" \
    | tee -a "$DATA_DIR"/node.log
  fi
)

# Run cardano-node under an accelerated wallclock. Thin wrapper around
# run-node-faketime that takes a numeric multiplier rather than a raw
# libfaketime spec, so callers don't have to remember the '+0 xN' form.
#
# Usage: faketime-fast RATE
#   RATE -- wallclock multiplier (e.g. 10 for 10x faster, 0.5 for half speed)
#
# Example: faketime-fast 10
#   cardano-node sees wallclock advance 10x real time; useful for replay
#   when catching up a truncated chainDB.
faketime-fast() (
  if [ "$#" -ne 1 ]; then
    echo "Usage: faketime-fast RATE" >&2
    echo "  RATE -- wallclock multiplier (e.g. 10 for 10x faster, 0.5 for half)" >&2
    exit 1
  fi

  run-node-faketime "+0 x$1"
)

# Run cardano-node under an accelerated wallclock, starting from an absolute
# timestamp. Wrapper around run-node-faketime that converts the timestamp
# to the space-separated form ('@YYYY-MM-DD HH:MM:SS xRATE'). The leading
# '@' marks the value as absolute for libfaketime's parse_ft_string when
# combined with a rate; without it the parser rejects the spec. The
# upstream run-node-faketime detects the ' x' rate token and adds the
# '-f' flag (skipping faketime's 'date -d' pre-validation) plus
# 'env TZ=UTC' (so the space-separated datetime is interpreted as UTC).
#
# Usage: faketime-fast-at ISO_TIMESTAMP RATE
#   ISO_TIMESTAMP -- anything 'date -u -d' accepts (e.g. 2026-04-15T16:00:00Z)
#   RATE          -- wallclock multiplier (e.g. 100 for 100x faster)
#
# Example:
#   faketime-fast-at \
#     "$(date -u -d "$START_TIME + 277195 seconds" "+%Y-%m-%dT%H:%M:%SZ")" \
#     100
faketime-fast-at() (
  if [ "$#" -ne 2 ]; then
    echo "Usage: faketime-fast-at ISO_TIMESTAMP RATE" >&2
    echo "  ISO_TIMESTAMP -- anything 'date -u -d' accepts (e.g. 2026-04-15T16:00:00Z)" >&2
    echo "  RATE          -- wallclock multiplier (e.g. 100 for 100x faster)" >&2
    exit 1
  fi

  local fts
  if ! fts=$(date -u -d "$1" "+%Y-%m-%d %H:%M:%S" 2>/dev/null); then
    echo "ERROR: could not parse '$1' as a date" >&2
    exit 1
  fi

  run-node-faketime "@$fts x$2"
)

synth-prep() (
  echo "Prepping for block synthesis..."
  cp "$DATA_DIR"/db/protocolMagicId "$DATA_DIR"/
  rm "$DATA_DIR"/db/{clean,gsm,lock,protocolMagicId} -rf
)

synth-restore() (
  cp "$DATA_DIR"/protocolMagicId "$DATA_DIR"/db/
  echo "Synthesis clean up complete."
)

synth-slots() (
  if [ "${USE_SHELL_BINS:-}" = "true" ]; then
    CMD=$(alias db-synthesizer | cut -d"'" -f2)
  elif use_cardano_ng; then
    CMD="db-synthesizer-ng"
  else
    CMD="db-synthesizer"
  fi

  synth-prep
  # db-synthesizer expects only the opcert, VRF and KES for each pool.
  "$CMD" \
    --config "$DATA_DIR"/node-config.json \
    --db "$DATA_DIR"/db \
    --bulk-credentials-file <(jq -c 'map(.[0:3])' "$GENESIS_DIR/bulk.creds.all.json") \
    -a \
    -s "$1"
  synth-restore
)

synth-epochs() (
  if [ "${USE_SHELL_BINS:-}" = "true" ]; then
    CMD=$(alias db-synthesizer | cut -d"'" -f2)
  elif use_cardano_ng; then
    CMD="db-synthesizer-ng"
  else
    CMD="db-synthesizer"
  fi

  synth-prep
  "$CMD" \
    --config "$DATA_DIR"/node-config.json \
    --db "$DATA_DIR"/db \
    --bulk-credentials-file "$GENESIS_DIR/bulk.creds.all.json" \
    -a \
    -e "$1"
  synth-restore
)

wait-for-mempool() (
  [[ -n "${CARDANO_CLI:-}" ]] || select_cardano_binaries
  while true; do
    [ "$("$CARDANO_CLI" latest query tx-mempool info | jq -re .numberOfTxs || true)" = "0" ] && break
    echo "Waiting for the mempool to settle..."
    sleep 2
  done
  echo "Mempool is clear..."
)

# wait-for-tx TXID [seconds] waits for absence from this node's mempool.
# An evicted or unseen tx is also absent. To wait for a spendable output,
# use wait-for-tx "${txid}#0" (or another output index) before spending it.
wait-for-tx() (
  set -o pipefail
  local target=${1:-} limit=${2:-600} deadline remaining ready message
  local -a query
  if [[ $# -gt 2 || ! $target =~ ^[[:xdigit:]]{64}(#(0|[1-9][0-9]*))?$ || ! $limit =~ ^[1-9][0-9]*$ ]]; then
    echo "Usage: wait-for-tx TXID[#INDEX] [timeout-seconds]" >&2
    return 2
  fi

  [[ -n "${CARDANO_CLI:-}" ]] || select_cardano_binaries
  target=$(tr 'A-F' 'a-f' <<< "$target")
  if [[ $target == *#* ]]; then
    query=(utxo --tx-in "$target" --output-json)
    message="$target is in the current UTxO set"
  else
    query=(tx-mempool tx-exists "$target")
    message="$target is absent from the local mempool"
  fi

  echo "Waiting until $message..." >&2
  deadline=$((SECONDS + limit))
  while (( (remaining = deadline - SECONDS) > 0 )); do
    if ! ready=$(timeout "$remaining" "$CARDANO_CLI" latest query "${query[@]}" |
      jq -er --arg target "$target" '
        if ($target | contains("#")) then has($target)
        else .exists | select(type == "boolean") | not
        end | tostring
      '); then
      echo "Failed to query $target" >&2
      return 1
    fi
    if [[ $ready == true ]]; then
      echo "$message"
      return 0
    fi
    remaining=$((deadline - SECONDS))
    (( remaining > 0 )) || break
    sleep "$((remaining < 2 ? remaining : 2))" || return 1
  done
  echo "Timed out after ${limit}s waiting for $target" >&2
  return 1
)

wait-for-tip() (
  TYPE="$1"
  TARGET="$2"
  [[ -n "${CARDANO_CLI:-}" ]] || select_cardano_binaries
  while true; do
    [ "$("$CARDANO_CLI" latest query tip | jq -re ".$TYPE" || true)" = "$TARGET" ] && break
    sleep 2
  done
)
