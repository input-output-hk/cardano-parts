import? 'scripts/recipes/ai.just'
import? 'scripts/recipes/aws.just'
import? 'scripts/recipes/demo.just'
import? 'scripts/recipes/custom.just'
import? 'scripts/recipes/governance.just'

set shell := ["bash", "-uc"]
set positional-arguments
alias terraform := tofu
alias tf := tofu

# Defaults
null := ""
stateDir := "STATEDIR=" + statePrefix / '$(basename -- "$(git remote get-url origin)")'
statePrefix := "~/.local/share"

# Machines provisioned directly by tofu, not managed by colmena/NixOS
# The list structure should be like: ["machine-a", "machine-b"] with optional comma delimiter
nonNixosMachines := '[]'

# Leios prototype pin. The ouroboros-leios repo publishes authoritative
# `prototype-2026wNN` release tags that each expose a buildable
# `#cardano-node-leios` attribute. `start-node leios` builds directly from this
# tag so no ouroboros-leios flake input (and its heavy source closure) has to be
# imposed on downstreams that don't do heavier leios work. Bump this (or set
# LEIOS_TAG) to advance the pin; keep it in sync with any deployed
# cardano-node-leios input.
leiosTag := env_var_or_default("LEIOS_TAG", "prototype-2026w40a")

# Environment variables can be used to change the default template diff and path comparison sources.
# If TEMPLATE_PATH is set, it will have precedence, otherwise git url will be used for source templates.
templateBranch := env_var_or_default("TEMPLATE_BRANCH","main")
templatePath := env_var_or_default("TEMPLATE_PATH","no-path-given")
templateRepo := env_var_or_default("TEMPLATE_REPO","cardano-parts")
templateUrl := "https://raw.githubusercontent.com/input-output-hk/" + templateRepo + "/" + templateBranch + "/templates/cardano-parts-project"

# Common code
checkEnv := '''
  TESTNET_MAGIC="${2:-""}"
''' + checkEnvWithoutOverride + '''
  # Allow a magic override if the just recipe optional var is provided
  if ! [ -z "${TESTNET_MAGIC:-}" ]; then
    MAGIC="$TESTNET_MAGIC"
  fi
'''

checkEnvWithoutOverride := '''
  ENV="${1:-}"

  if ! [[ "$ENV" =~ ^mainnet$|^preprod$|^preview$|^dijkstra$|^demo$|^leios$|^sanchonet$ ]]; then
    >&2 echo "Error: only node environments for demo, dijkstra, leios, mainnet, preprod, preview and sanchonet are supported"
    >&2 echo "Usage: just set-default-cardano-env <env>"
    exit 1
  fi

  if [ "$ENV" = "mainnet" ]; then
    MAGIC="764824073"
  elif [ "$ENV" = "preprod" ]; then
    MAGIC="1"
  elif [ "$ENV" = "preview" ]; then
    MAGIC="2"
  elif [ "$ENV" = "sanchonet" ]; then
    MAGIC="4"
  elif [ "$ENV" = "dijkstra" ]; then
    MAGIC="6"
  elif [ "$ENV" = "leios" ]; then
    MAGIC="164"
  elif [ "$ENV" = "demo" ]; then
    MAGIC="42"
  fi
'''

checkSshConfig := '''
  if not (".ssh_config" | path exists) {
    print -e $"(ansi "bg_light_red")Please run:(ansi reset) `just save-ssh-config` first to create the .ssh_config file"
    exit 1
  }

  def file-ts [path] {
    if ($path | path exists) {
      (stat -c %Y $path) | into int
    } else {
      0
    }
  }

  def list-diff [left right lName rName] {
    {
      $lName: ($left | where $it not-in $right)
      $rName: ($right | where $it not-in $left)
      eq: ($left | where $it in $right)
    }
      | transpose where item
      | flatten
      | select item where
      | where where != "eq"
      | sort-by item
      | enumerate
      | each { |r| { index: ($r.index + 1) } | merge $r.item }
  }

  const checkFile = ".consistency-check-ts"
  const hasIpModule = ("flake/nixosModules/ips-DONT-COMMIT.nix" | path exists)

  let runCheck = if ($checkFile | path exists) {
    let checkTs = (file-ts $checkFile)
    let colmenaTs = (file-ts "flake/colmena.nix")
    let sshHostsTs = (file-ts ".ssh_config")
    let moduleIpsTs = (file-ts "flake/nixosModules/ips-DONT-COMMIT.nix")
    ($checkTs < $colmenaTs) or ($checkTs < $sshHostsTs) or ($checkTs < $moduleIpsTs)
  } else {
    true
  }

  if $runCheck {
    print -e "Checking nixosCfg, sshCfg, and ipModuleCfg for consistency..."

    let nonNixosMachines = ''' + nonNixosMachines + '''

    let nixosCfg = (nix eval --json ".#nixosConfigurations" --apply "builtins.attrNames" | from json)

    let sshCfg = (
      open .ssh_config
      | collect
      | parse --regex `(?m)Host (.*)\n\s+HostName (.*)`
      | rename machine ip
      | sort-by machine
    )

    let ssh4Cfg = (
      $sshCfg
      | where ($it.machine | str ends-with ".ipv4")
      | rename machine pubIpv4
      | update machine { $in | str replace ".ipv4" "" }
      | update pubIpv4 { $in | if $in == "unavailable.ipv4" { null } else { $in } }
      | sort-by machine
    )

    let ssh6Cfg = (
      $sshCfg
      | where ($it.machine | str ends-with ".ipv6")
      | rename machine pubIpv6
      | update machine { $in | str replace ".ipv6" "" }
      | update pubIpv6 { $in | if $in == "unavailable.ipv6" { null } else { $in } }
      | sort-by machine
    )

    let moduleIps = if $hasIpModule {
      open flake/nixosModules/ips-DONT-COMMIT.nix
      | collect
      | parse --regex `(?ms)(.*)^  };\nin {.*`
      | get capture0
      | parse --regex `(?m)    (?<machine>.*) = {$\n(\s+privateIpv4 = \"(?<privIpv4>.*)";\n)?(\s+publicIpv4 = \"(?<pubIpv4>.*)";\n)?(\s+publicIpv6 = \"(?<pubIpv6>.*)";\n)?\s+};`
      | select machine privIpv4 pubIpv4 pubIpv6
      | update cells { if ($in | is-empty) { null } else { $in } }
      | where {|r| ($nonNixosMachines | where {|m| $m == $r.machine} | is-empty) }
      | sort-by machine
    } else {
      []
    }

    let ssh4NixosCfg = ($ssh4Cfg | where {|r| ($nonNixosMachines | where {|m| $m == $r.machine} | is-empty) })
    let ssh6NixosCfg = ($ssh6Cfg | where {|r| ($nonNixosMachines | where {|m| $m == $r.machine} | is-empty) })

    let comparisons = [
      {
        label: "NixosConfigurations vs SSH hosts",
        result: (list-diff $nixosCfg ($ssh4NixosCfg | get machine) onlyInNixosCfg onlyInSshCfg),
        hint: "just save-ssh-config or just tf apply"
      }
      {
        label: "SSH IPv4 vs SSH IPv6 machines",
        result: (list-diff ($ssh4NixosCfg | get machine) ($ssh6NixosCfg | get machine) onlyInSsh4Cfg onlyInSsh6Cfg),
        hint: "just save-ssh-config or just tf apply"
      }
      {
        label: "NixosConfigurations vs IP module machines",
        result: (if $hasIpModule {
          list-diff $nixosCfg ($moduleIps | get machine) onlyInNixosCfg onlyInIpsModuleCfg
        } else {[]}),
        hint: "just update-ips"
      }
      {
        label: "SSH public IPv4 vs IP module IPv4 values",
        result: (if $hasIpModule {
          list-diff ($ssh4NixosCfg | get pubIpv4) ($moduleIps | get pubIpv4) onlyInSshCfg onlyInIpsModuleCfg
        } else {[]}),
        hint: "just update-ips"
      }
      {
        label: "SSH public IPv6 vs IP module IPv6 values",
        result: (if $hasIpModule {
          list-diff ($ssh6NixosCfg | get pubIpv6) ($moduleIps | get pubIpv6) onlyInSshCfg onlyInIpsModuleCfg
        } else {[]}),
        hint: "just update-ips"
      }
    ]

    let inconsistent = (
      $comparisons
      | where {|comp| $comp.result | is-not-empty}
    )

    $inconsistent | each {|comp|
      print -e $"(ansi "bg_light_red")WARNING:(ansi reset) ($comp.label)"
      print -e $"         You may need to run `($comp.hint)`"
      print -e "         Differences found are:"
      print -e $comp.result
      print -e ""
    }

    if ($inconsistent | is-empty) {
      touch $checkFile
    }
  }
'''

checkSshKey := '''
  if not ('.ssh_key' | path exists) {
    just save-bootstrap-ssh-key
  }
'''

sopsConfigSetup := '''
  # To support searching for sops config files from the target path rather than cwd up,
  # implement a userland solution until natively sops supported.
  #
  # This enables $NO_DEPLOY_DIR to be separate from the default $STAKE_POOL_DIR/no-deploy default location.
  # Ref: https://github.com/getsops/sops/issues/242#issuecomment-999809670
  function sops_config() {
    # Suppress xtrace on this fn as the return string is observed from the caller's output
    { SHOPTS="$-"; set +x; } 2> /dev/null

    FILE="$1"
    CONFIG_DIR=$(dirname "$(realpath "$FILE")")
    while ! [ -f "$CONFIG_DIR/.sops.yaml" ]; do
      if [ "$CONFIG_DIR" = "/" ]; then
        >&2 echo "error: no .sops.yaml file was found while walking the directory structure upwards from the target file: \"$FILE\""
        exit 1
      fi
      CONFIG_DIR=$(dirname "$CONFIG_DIR")
      done

    echo "$CONFIG_DIR/.sops.yaml"

    # Reset the xtrace option to its state prior to suppression
    [ -n "${SHOPTS//[^x]/}" ] && set -x
  }
'''

# List all just recipes available
default:
  @just --list

# Deploy select machines
apply *ARGS:
  colmena apply --verbose --on {{ARGS}}

# Deploy all machines
apply-all *ARGS:
  colmena apply --verbose {{ARGS}}

# Deploy select machines with the bootstrap key
apply-bootstrap *ARGS:
  #!/usr/bin/env bash
  set -euo pipefail

  [ -f .ssh_key ] || just save-bootstrap-ssh-key

  sed '/^Host /a\  IdentityFile .ssh_key\n  IdentitiesOnly yes' .ssh_config > .ssh_config_bootstrap
  SSH_CONFIG_FILE=".ssh_config_bootstrap" just apply {{ARGS}}
  rm .ssh_config_bootstrap

# Build a nixos configuration
build-machine MACHINE *ARGS:
  nix build -L .#nixosConfigurations.{{MACHINE}}.config.system.build.toplevel {{ARGS}}

# Build all nixosConfigurations
build-machines *ARGS:
  #!/usr/bin/env nu
  let nodes = (nix eval --json '.#nixosConfigurations' --apply builtins.attrNames | from json)
  for node in $nodes {just build-machine $node {{ARGS}}}

# Run a local cardano-testnet
cardano-testnet isNg *ARGS:
  #!/usr/bin/env bash
  set -euo pipefail

  if [ "{{isNg}}" = "true" ]; then
    CARDANO_CLI=$(command -v cardano-cli-ng)
    CARDANO_NODE=$(command -v cardano-node-ng)
    CARDANO_TESTNET="cardano-testnet-ng"
  elif [ "{{isNg}}" = "false" ]; then
    CARDANO_CLI=$(command -v cardano-cli)
    CARDANO_NODE=$(command -v cardano-node)
    CARDANO_TESTNET="cardano-testnet"
  else
    echo "ERROR: isNg must be either true to use the pre-release (aka next generation or \"ng\") version of node and cli,"
    echo "       or false to use the release version of node and cli."
    exit 1
  fi

  export CARDANO_CLI
  export CARDANO_NODE
  eval "$CARDANO_TESTNET" {{ARGS}}

# Deploy a cloudFormation stack
cf STACKNAME:
  #!/usr/bin/env nu
  mkdir cloudFormation
  let secretName = (nix eval --raw '.#cardano-parts.cluster.infra.generic.costCenter')
  let costCenter = (
    just sops-decrypt-binary secrets/tf/cluster.tfvars
    | lines
    | where { |it| $it =~ $secretName }
    | parse $"($secretName) = \"{secret}\""
    | get 0.secret
    | to text
  )
  nix eval --json '.#cloudFormation.{{STACKNAME}}' | from json | save --force 'cloudFormation/{{STACKNAME}}.json'
  rain deploy --debug --params costCenter=($costCenter) --termination-protection ./cloudFormation/{{STACKNAME}}.json

# Prep dbsync for delegation analysis
dbsync-prep ENV HOST ACCTS="501":
  #!/usr/bin/env bash
  set -euo pipefail
  {{checkEnvWithoutOverride}}

  source scripts/bash-fns.sh
  set_cardano_tools "$ENV"

  network_args=(--testnet-magic "$MAGIC")
  if [[ "$ENV" == mainnet ]]; then
    network_args=()
  fi
  TMPFILE="/tmp/create-faucet-stake-keys-table-{{ENV}}.sql"

  echo "Creating stake key sql injection command for environment {{ENV}} (this will take a minute)..."
  NOMENU=true \
  scripts/setup-delegation-accounts.py \
    --print-only \
    "${network_args[@]}" \
    --wallet-mnemonic <(sops -d "secrets/envs/{{ENV}}/utxo-keys/faucet.mnemonic") \
    --signing-key-file <(sops -d "secrets/envs/{{ENV}}/utxo-keys/rich-utxo.skey") \
    --num-accounts {{ACCTS}} \
    > "$TMPFILE"

  echo
  echo "Pushing stake key sql injection command for environment {{ENV}}..."
  just scp "$TMPFILE" {{HOST}}:"$TMPFILE"

  echo
  echo "Executing stake key sql injection command for environment {{ENV}}..."
  just ssh {{HOST}} -t "psql -XU cexplorer cexplorer < \"$TMPFILE\""

# Start a remote dbsync psql session
dbsync-psql HOSTNAME:
  #!/usr/bin/env bash
  just ssh {{HOSTNAME}} -t 'psql -U cexplorer cexplorer'

# Analyze pool performance
dbsync-pool-analyze HOSTNAME TABLE="summary" PSQL_ARGS="-xX" LOVELACE="2E12":
  #!/usr/bin/env bash
  set -euo pipefail
  echo "Pushing pool analysis sql command on {{HOSTNAME}}..."
  just scp scripts/dbsync-pool-perf.sql {{HOSTNAME}}:/tmp/

  echo
  echo "Executing pool analysis sql command on host {{HOSTNAME}} with:"
  echo "  Table: {{TABLE}}"
  echo "  Psql args: \"{{PSQL_ARGS}}\""
  echo "  Lovelace threshold (lt): {{LOVELACE}}"

  QUERY=$(just ssh {{HOSTNAME}} -t "'psql -P pager=off -v table={{TABLE}} -v lovelace={{LOVELACE}} -U cexplorer cexplorer {{PSQL_ARGS}} < /tmp/dbsync-pool-perf.sql'")
  if [ "{{TABLE}}" = "summary" ] && [ "{{PSQL_ARGS}}" = "-xX" ]; then
    echo
    echo "Query output:"
    echo "$QUERY" | tail -n +2
    echo

    JSON=$(grep -oP '^faucet_pool_summary_json[[:space:]]+\| \K{.*$' <<< "$QUERY" | jq .)
    DEDELEGATE_POOLS=$(jq '.faucet_to_dedelegate' <<< "$JSON")
    echo "$JSON"
    echo

    echo "Faucet pools to de-delegate are:"
    echo "$DEDELEGATE_POOLS"
    echo

    if [ "$DEDELEGATE_POOLS" != "null" ]; then
      echo "The string of indexes of faucet pools to de-delegate from the JSON above are:"
      jq -r '.faucet_to_dedelegate | to_entries | map(.key) | join(" ")' <<< "$JSON"
      echo

      MAX_SHIFT=$(grep -oP '^faucet_pool_to_dedelegate_shift_pct[[:space:]]+\| \K.*$' <<< "$QUERY")
      echo "The maximum percentage difference de-delegation of all these pools will make in chain density is: $MAX_SHIFT"
    else
      echo "There are no faucet delegated non-performing pools to de-delegate at this time."
    fi
  else
    echo "$QUERY"
  fi

# De-delegation pools for given faucet stake indexes
dedelegate-pools ENV *IDXS=null:
  #!/usr/bin/env bash
  set -euo pipefail
  {{checkEnvWithoutOverride}}

  if ! [[ "$ENV" =~ ^dijkstra$|^leios$|^preprod$|^preview$|^sanchonet$ ]]; then
    echo "Error: only node environments for preprod, preview, dijkstra, leios and sanchonet are supported"
    exit 1
  fi

  if [ "{{ENV}}" = "mainnet" ]; then
    echo "Dedelegation cannot be performed on the mainnet environment"
    exit 1
  fi

  source <(just set-default-cardano-env "{{ENV}}")

  TIP=$(just query-tip "{{ENV}}")
  if [ "$(jq -re .syncProgress <<< "$TIP")" != "100.00" ]; then
    echo "Please wait until the local tip of environment {{ENV}} is 100.00 before dedelegation"
    exit 1
  fi

  ERA=latest
  if [[ "$ENV" == preview ]]; then
    ERA="${ERA_CMD:-$(jq -re .era <<< "$TIP" | tr '[:upper:]' '[:lower:]')}"
  fi

  source scripts/bash-fns.sh
  set_cardano_tools "$ENV"

  echo
  read -p "Press any key to start de-delegating {{ENV}} faucet pool delegations for stake key indexes {{IDXS}}" -n 1 -r -s
  echo
  echo "Starting de-delegation of the following stake key indexes: {{IDXS}}"
  for i in {{IDXS}}; do
    echo "De-delegating index $i"
    NOMENU=true ERA_CMD="$ERA" scripts/restore-delegation-accounts.py \
      --testnet-magic "$MAGIC" \
      --signing-key-file <(just sops-decrypt-binary "secrets/envs/{{ENV}}/utxo-keys/rich-utxo.skey") \
      --wallet-mnemonic <(just sops-decrypt-binary "secrets/envs/{{ENV}}/utxo-keys/faucet.mnemonic") \
      --delegation-index "$i"

    TXID=$("$CARDANO_CLI" "$ERA" transaction txid --tx-file tx-deleg-account-$i-restore.txsigned | jq -r .txhash)
    EXISTS="true"

    while [ "$EXISTS" = "true" ]; do
      EXISTS=$("$CARDANO_CLI" "$ERA" query tx-mempool tx-exists $TXID | jq -r .exists || true)
      if [ "$EXISTS" = "true" ]; then
        echo "Pool de-delegation index $i tx still exists in the mempool, sleeping 5s: $TXID"
      else
        echo "Pool de-delegation index $i tx has been removed from the mempool."
      fi
      sleep 5
    done
    echo
    echo
  done

# Get a wallet address from mnemonic file
gen-payment-address FILE OFFSET="0":
  cardano-address key from-recovery-phrase Shelley < {{FILE}} \
    | cardano-address key child 1852H/1815H/0H/0/{{OFFSET}} \
    | cardano-address key public --with-chain-code \
    | cardano-address address payment --network-tag testnet

# Standard lint check
lint:
  deadnix -f
  statix check

# List machines
list-machines:
  #!/usr/bin/env nu

  def safe-run [block msg] {
    let res = (do -i $block | complete)
    if $res.exit_code != 0 {
      print $msg
      print "The output was:"
      print
      print $res
      exit 1
    }
    $res.stdout
  }

  def default-row [machine] {
    {
      Name: $machine,
      Nix: $"(ansi green)OK",
      pubIpv4: $"(ansi red)--",
      pubIpv6: $"(ansi red)--",
      Id: $"(ansi red)--",
      Type: $"(ansi red)--"
      Region: $"(ansi red)--"
    }
  }

  def main [] {
    {{checkSshConfig}}

    let nixosJson = (safe-run { ^nix eval --json ".#nixosConfigurations" --apply "builtins.attrNames" } "Nix eval failed.")
    let sshJson = (safe-run { ^scj dump /dev/stdout -c .ssh_config } "scj failed.")

    let baseTable = ($nixosJson | from json | each { |it| default-row $it })
    let sshTable = ($sshJson | from json | where {|e| $e | get -o HostName | is-not-empty } | reject -o ProxyCommand)

    let mergeTable = (
      $sshTable | reduce --fold $baseTable { |it, acc|
        let host = $it.Host
        let hostData = $it.HostName
        let machine = ($host | str replace -r '\.ipv(4|6)$' '')

        let update = if ($host | str ends-with ".ipv4") {
          { pubIpv4: $hostData, Region: $it.Tag }
        } else if ($host | str ends-with ".ipv6") {
          { pubIpv6: $hostData }
        } else {
          { Id: $hostData, Type: $it.Tag }
        }

        if ($acc | any {|row| $row.Name == $machine }) {
          $acc | each {|row|
            if $row.Name == $machine {
              $row | merge $update
            } else {
              $row
            }
          }
        } else {
          $acc ++ [ (default-row $machine | merge $update) ]
        }
      }
    )

    $mergeTable
      | sort-by Name
      | enumerate
      | each { |r| { index: ($r.index + 1) } | merge $r.item }
  }

# Copy a nix store path to a machine and pin it with a gc root
nix-copy-to-machine MACHINE STORE_PATH:
  #!/usr/bin/env bash
  set -euo pipefail
  echo "Copying {{STORE_PATH}} to {{MACHINE}}..."
  NIX_SSHOPTS="-F $(pwd)/.ssh_config" nix copy --to "ssh://{{MACHINE}}" "{{STORE_PATH}}"
  echo "Creating GC root on {{MACHINE}}..."
  just ssh {{MACHINE}} "nix-store --add-root /nix/var/nix/gcroots/$(basename {{STORE_PATH}}) --realise {{STORE_PATH}}"
  echo "Done. Store path pinned on {{MACHINE}}."

# Pin a path to the local nix store
nix-store-pin PATH:
  #!/usr/bin/env bash
  set -euo pipefail
  echo "Adding {{PATH}} to the nix store..."
  STORE_PATH=$(nix store add "{{PATH}}")
  echo "Creating GC root..."
  sudo nix-store --add-root "/nix/var/nix/gcroots/$(basename "$STORE_PATH")" --realise "$STORE_PATH"
  echo "Done. Stored and pinned at: $STORE_PATH"

# Query the tip of all running envs
query-tip-all:
  #!/usr/bin/env bash
  set -euo pipefail
  QUERIED=0
  for i in mainnet preprod preview dijkstra demo leios sanchonet; do
    TIP=$(just query-tip $i 2>&1) && {
      echo "Environment: $i"
      echo "$TIP"
      echo
      QUERIED=$((QUERIED + 1))
    }
  done
  [ "$QUERIED" = "0" ] && echo "No environments running." || true

# Query the current envs tip
query-tip ENV TESTNET_MAGIC=null:
  #!/usr/bin/env bash
  set -euo pipefail
  {{checkEnv}}
  {{stateDir}}

  source scripts/bash-fns.sh
  set_cardano_tools "$ENV"

  eval "$CARDANO_CLI" latest query tip \
    --socket-path "$STATEDIR/node-{{ENV}}.socket" \
    --testnet-magic "$MAGIC"

# Save the cluster bootstrap ssh key
save-bootstrap-ssh-key:
  #!/usr/bin/env nu
  print "Retrieving ssh key from tofu..."
  nix build ".#opentofu.cluster" --out-link terraform.tf.json
  tofu init -reconfigure
  tofu workspace select -or-create cluster
  let tf = (tofu show -json | from json)
  let key = ($tf.values.root_module.resources | where type == tls_private_key and name == bootstrap)
  $key.values.private_key_openssh | to text | save --force .ssh_key
  chmod 0600 .ssh_key

# Save bulk credentials from select commit
save-bulk-creds ENV COMMIT="HEAD":
  #!/usr/bin/env bash
  mkdir -p workbench/custom/rundir
  DATE=$(git show --no-patch --format=%cs {{COMMIT}})
  for i in 1 2 3; do
    sops --config /dev/null --input-type binary --output-type binary --decrypt \
    <(git cat-file blob "{{COMMIT}}:secrets/groups/{{ENV}}$i/no-deploy/bulk.creds.pools.json") \
    | jq -r '.[]'
  done \
    | jq -s \
      > "workbench/custom/rundir/bulk.creds.secret.{{ENV}}.{{COMMIT}}.$DATE.pools.json"

  echo
  echo "Bulk credentials file for environment {{ENV}}, commit {{COMMIT}} has been saved at:"
  echo "  workbench/custom/rundir/bulk.creds.secret.{{ENV}}.{{COMMIT}}.$DATE.pools.json"
  echo
  echo "Do not commit this file and delete it when local workbench work is completed."

# Save ssh config
save-ssh-config:
  #!/usr/bin/env nu
  print "Retrieving ssh config from tofu..."
  nix build ".#opentofu.cluster" --out-link terraform.tf.json
  tofu init -reconfigure
  tofu workspace select -or-create cluster
  let tf = (tofu show -json | from json)
  let key = ($tf.values.root_module.resources | where type == local_file and name == ssh_config)
  $key.values.content | (parse --regex '(?ms)(.*)\n').capture0 | to text | save --force .ssh_config
  chmod 0600 .ssh_config

# Set the shell's node connection and tool defaults for a network
set-default-cardano-env ENV TESTNET_MAGIC=null:
  #!/usr/bin/env bash
  set -euo pipefail
  # Propagate failures through source <(...) instead of sourcing an empty file.
  trap 'echo "return 1"' EXIT
  {{checkEnv}}
  {{stateDir}}

  # The log and socket file may not exist immediately upon node startup, so only check for the pid file
  if ! [ -s "$STATEDIR/node-{{ENV}}.pid" ]; then
    >&2 echo "Error: Environment {{ENV}} does not appear to be running as $STATEDIR/node-{{ENV}}.pid does not exist"
    exit 1
  fi

  source scripts/bash-fns.sh
  set_cardano_tools "$ENV"

  ln -sfv "$STATEDIR/node-$ENV.socket" node.socket >&2
  ln -sfv "$STATEDIR/node-$ENV.log" node.log >&2
  >&2 echo ""
  >&2 echo "To set environment variables in your shell, run:"
  >&2 echo "  source <(just set-default-cardano-env \"{{ENV}}\")"

  trap - EXIT
  printf 'export CARDANO_NODE_SOCKET_PATH=%q\n' "$PWD/node.socket"
  printf 'export CARDANO_NODE_NETWORK_ID=%q\nexport TESTNET_MAGIC=%q\n' "$MAGIC" "$MAGIC"
  printf 'export CARDANO_DEFAULT_UNSTABLE=%q\n' "$CARDANO_DEFAULT_UNSTABLE"
  printf 'export CARDANO_DEFAULT_UNSTABLE_LIB=%q\n' "$CARDANO_DEFAULT_UNSTABLE_LIB"
  printf 'export CARDANO_DEFAULT_UNSTABLE_MITHRIL=%q\n' "$CARDANO_DEFAULT_UNSTABLE_MITHRIL"

# Show local tool selections with current overrides for one or all networks
show-tool-defaults ENV="":
  #!/usr/bin/env bash
  set -euo pipefail
  source scripts/bash-fns.sh
  load_cardano_defaults
  networks="${1:-}"
  if [[ -z "$networks" ]]; then
    networks=$(jq -er 'keys[]' <<< "$CARDANO_ENV_DEFAULTS")
  fi

  row() { printf '%-12s %-16s %-10s %-14s %-18s %s\n' "$@"; }
  row NETWORK CLI UNSTABLE UNSTABLE_LIB UNSTABLE_MITHRIL UNSTABLE_DBSYNC
  while IFS= read -r network; do
    (
      set_cardano_tools "$network"
      row "$network" "$CARDANO_CLI" "${UNSTABLE:-$CARDANO_DEFAULT_UNSTABLE}" \
        "${UNSTABLE_LIB:-$CARDANO_DEFAULT_UNSTABLE_LIB}" "${UNSTABLE_MITHRIL:-$CARDANO_DEFAULT_UNSTABLE_MITHRIL}" "$CARDANO_DBSYNC_NG"
    )
  done <<< "$networks"
  echo
  echo "UNSTABLE, UNSTABLE_LIB and UNSTABLE_MITHRIL override the selected network's defaults."
  echo "Process-compose uses the Nix defaults, including DB Sync, regardless of shell overrides."
  echo "Leios start-node and pinned CLI recipes use the prototype binaries."

# Show nix flake details
show-flake *ARGS:
  nix flake show --allow-import-from-derivation {{ARGS}}

# Show DNS nameservers
show-nameservers:
  #!/usr/bin/env nu
  let domain = (nix eval --raw '.#cardano-parts.cluster.infra.aws.domain')
  let zones = (aws route53 list-hosted-zones-by-name | from json).HostedZones
  let id = ($zones | where Name == $"($domain).").Id.0
  let sets = (aws route53 list-resource-record-sets --hosted-zone-id $id | from json).ResourceRecordSets
  let ns = ($sets | where Type == "NS").ResourceRecords.0.Value
  print "Nameservers for the following hosted zone need to be added to the NS record of the delegating authority"
  print $"Nameservers for domain: ($domain) \(hosted zone id: ($id)) are:"
  print ($ns | to text)

# Decrypt a file to stdout using .sops.yaml rules
sops-decrypt-binary FILE:
  #!/usr/bin/env bash
  set -euo pipefail
  {{sopsConfigSetup}}
  [ -n "${DEBUG:-}" ] && set -x

  # Default to stdout decrypted output.
  # This supports the common use case of obtaining decrypted state for cmd arg input while leaving the encrypted file intact on disk.
  sops --config "$(sops_config "{{FILE}}")" --input-type binary --output-type binary --decrypt "{{FILE}}"

# Decrypt a file in place using .sops.yaml rules
sops-decrypt-binary-in-place FILE:
  #!/usr/bin/env bash
  set -euo pipefail
  {{sopsConfigSetup}}
  [ -n "${DEBUG:-}" ] && set -x

  sops --config "$(sops_config "{{FILE}}")" --input-type binary --output-type binary --decrypt "{{FILE}}" | sponge "{{FILE}}"

# Encrypt a file in place using .sops.yaml rules
sops-encrypt-binary FILE:
  #!/usr/bin/env bash
  set -euo pipefail
  {{sopsConfigSetup}}
  [ -n "${DEBUG:-}" ] && set -x

  # Default to in-place encrypted output.
  # This supports the common use case of first time encrypting plaintext state for public storage, ex: git repo commit.
  sops --config "$(sops_config "{{FILE}}")" --input-type binary --output-type binary --encrypt "{{FILE}}" | sponge "{{FILE}}"

# Rotate sops encryption using .sops.yaml rules
sops-rotate-binary FILE:
  #!/usr/bin/env bash
  set -euo pipefail
  {{sopsConfigSetup}}
  [ -n "${DEBUG:-}" ] && set -x

  # Default to in-place encryption rotation.
  # This supports the common use case of rekeying, for example if recipient keys have changed.
  just sops-decrypt-binary "{{FILE}}" | sponge "{{FILE}}"
  just sops-encrypt-binary "{{FILE}}"

# Scp using repo ssh config
scp *ARGS:
  #!/usr/bin/env nu
  {{checkSshConfig}}
  scp -o LogLevel=ERROR -F .ssh_config {{ARGS}}

# Ssh using repo ssh config
ssh HOSTNAME *ARGS:
  #!/usr/bin/env nu
  {{checkSshConfig}}
  ssh -o LogLevel=ERROR -F .ssh_config "{{HOSTNAME}}" {{ARGS}}

# Generate example .ssh_config code
ssh-config-example:
  #!/usr/bin/env bash
  set -euo pipefail
  echo "The following config example shows the expected struct of the \".ssh_config\" file."
  echo "This may be used as a template if a custom .ssh_config file needs to be"
  echo "created and managed manually, for example, in a non-aws environment."
  echo
  echo "Note that per host customization should come after the HostName line to preserve pattern parsing!"
  echo
  echo "---"
  echo
  cat <<"EOF"
  Host *
    User root
    UserKnownHostsFile /dev/null
    StrictHostKeyChecking no
    ServerAliveCountMax 2
    ServerAliveInterval 60

  Host machine-example-1
    HostName i-EXAMPLE_AWS_EC2ID
    # Per host customization should come after the HostName line to preserve pattern parsing
    ProxyCommand sh -c "aws --region eu-central-1 ssm start-session --target %h --document-name AWS-StartSSHSession --parameters 'portNumber=%p'"
    Tag t3a.medium

  Host machine-example-1.ipv4
    HostName 1.2.3.5
    Tag eu-central-1

  Host machine-example-1.ipv6
    HostName ff00::01
  EOF

# Ssh using cluster bootstrap key
ssh-bootstrap HOSTNAME *ARGS:
  #!/usr/bin/env nu
  {{checkSshConfig}}
  {{checkSshKey}}
  ssh -o LogLevel=ERROR -o IdentitiesOnly=yes -F .ssh_config -i .ssh_key "{{HOSTNAME}}" {{ARGS}}

# Ssh to all
ssh-for-all *ARGS:
  #!/usr/bin/env nu
  let nodes = (nix eval --json '.#nixosConfigurations' --apply builtins.attrNames | from json)
  $nodes | par-each {|node|
    let result = (do -i { ^just ssh -q $node {{ARGS}} } | complete)
    {
      index: $node,
      result: $result
    }
  }

# Ssh for select
ssh-for-each HOSTNAMES *ARGS:
  colmena exec --verbose --parallel 0 --on "{{HOSTNAMES}}" {{ARGS}}

# List machine id, ipv4, ipv6, name or region based on regex pattern
ssh-list TYPE PATTERN:
  #!/usr/bin/env nu
  const type = "{{TYPE}}"

  let sshCfg = (
    scj dump /dev/stdout -c .ssh_config
      | from json
      | default "" Host
      | default "" HostName
  )

  if ($type == "id") {
    $sshCfg
      | where not ($it.Host =~ ".ipv(4|6)$")
      | where Host =~ "{{PATTERN}}"
      | get HostName
      | str join " "
  } else if ($type == "ipv4") {
    $sshCfg
      | where ($it.Host =~ ".ipv4$")
      | where Host =~ "{{PATTERN}}"
      | get HostName
      | str join " "
  } else if ($type == "ipv6") {
    $sshCfg
      | where ($it.Host =~ ".ipv6$")
      | where Host =~ "{{PATTERN}}"
      | get HostName
      | str join " "
  } else if ($type == "name") {
    $sshCfg
      | where not ($it.Host =~ ".ipv(4|6)$")
      | where Host =~ "{{PATTERN}}"
      | get Host
      | str join " "
  } else if ($type == "region") {
    $sshCfg
      | where ($it.Host =~ ".ipv4$")
      | where Host =~ "{{PATTERN}}"
      | get Tag
      | str join " "
  } else {
    print "The TYPE must be one of: id, ipv4, ipv6, name or region"
  }

# Start a local node for a specific env
start-node ENV:
  #!/usr/bin/env bash
  set -euo pipefail
  {{stateDir}}

  if ! [[ "{{ENV}}" =~ ^mainnet$|^preprod$|^preview$|^dijkstra$|^leios$|^sanchonet$ ]]; then
    echo "Error: only node environments for mainnet, preprod, preview, dijkstra, leios and sanchonet are supported for start-node recipe"
    exit 1
  fi

  source scripts/bash-fns.sh
  set_cardano_tools "{{ENV}}"

  # Stop any existing running local node env for a clean restart
  just stop-node "{{ENV}}"
  echo "Starting cardano-node for envrionment {{ENV}}"
  mkdir -p "$STATEDIR"

  if [[ "{{ENV}}" == leios ]]; then
    # Resolve the leios node. Two modes, auto-selected:
    #
    #   1. If this repo declares a `cardano-node-leios` flake input
    #      resolve the exact rev of the *inner*
    #      cardano-node it pins and build `#cardano-node` from it.
    #
    #   2. Otherwise build the authoritative `{{leiosTag}}` tag's own
    #      `#cardano-node-leios` attribute directly. No input required.
    LEIOS_PIN=""
    if [ -f flake.lock ]; then
      LEIOS_PIN=$(jq -r '
        .nodes["cardano-node-leios"] as $top
        | if ($top == null) then empty
          else (.nodes[$top.inputs["cardano-node-leios"]].locked) as $l
               | if ($l == null) then empty else "github:\($l.owner)/\($l.repo)/\($l.rev)" end
          end' flake.lock 2>/dev/null || true)
    fi

    if [ -n "$LEIOS_PIN" ]; then
      echo "Building leios cardano-node from pinned input: $LEIOS_PIN#cardano-node"
      NODE_REF="$LEIOS_PIN#cardano-node"
    else
      echo "No cardano-node-leios input; building ouroboros-leios {{leiosTag}}#cardano-node-leios"
      NODE_REF="github:input-output-hk/ouroboros-leios/{{leiosTag}}#cardano-node-leios"
    fi
    export CARDANO_NODE_SHELL_BIN="$(nix build -Lv "$NODE_REF" --no-link --print-out-paths)/bin/cardano-node"
    export USE_SHELL_BINS=true
  fi

  # Set required entrypoint vars and run node in a new nohup background session
  ENVIRONMENT="{{ENV}}" \
    USE_NODE_CONFIG_BP="${USE_NODE_CONFIG_BP:-false}" \
    DATA_DIR="$STATEDIR" \
    SOCKET_PATH="$STATEDIR/node-{{ENV}}.socket" \
    nohup setsid nix run .#run-cardano-node &> "$STATEDIR/node-{{ENV}}.log" & echo $! > "$STATEDIR/node-{{ENV}}.pid" &
  echo "Node started for {{ENV}}"
  echo ""
  echo "Set up your shell environment with:"
  echo "  source <(just set-default-cardano-env \"{{ENV}}\")"

# Stop all local nodes
stop-all:
  #!/usr/bin/env bash
  set -euo pipefail
  for i in mainnet preprod preview dijkstra demo leios sanchonet; do
    just stop-node $i
  done

# Stop a local node for a specific env
stop-node ENV:
  #!/usr/bin/env bash
  set -euo pipefail
  {{stateDir}}

  if [ -f "$STATEDIR/node-{{ENV}}.pid" ]; then
    echo "Stopping cardano-node for envrionment {{ENV}}"
    kill $(< "$STATEDIR/node-{{ENV}}.pid") 2> /dev/null || true
    rm -f "$STATEDIR/node-{{ENV}}.pid" "$STATEDIR/node-{{ENV}}.socket"
  fi

# Clone a cardano-parts template
template-clone FILE:
  #!/usr/bin/env bash
  set -euo pipefail

  # If a local copy already exists and there is a diff, force awareness
  if [ -f "{{FILE}}" ]; then
    if ! git diff-index --quiet HEAD -- "{{FILE}}"; then
      echo "A local copy exists with uncommitted git modifications: {{FILE}}"
      echo "Please commit or revert modifications and try again."
      exit 1
    fi
  else
    # Ensure the path to it exists
    mkdir -p "$(dirname "{{FILE}}")"
  fi

  TMPFILE=$(mktemp -t template-clone-XXXXXX)
  if [ "{{templatePath}}" = "no-path-given" ]; then
    echo "Retreiving a template file copy from:"
    echo "  {{templateUrl}}/{{FILE}}"
    if ! curl -H 'Cache-Control: no-cache' -sL "{{templateUrl}}/{{FILE}}" > "$TMPFILE"; then
      echo "Unable to curl the requested resource successfully with:"
      echo "curl -H 'Cache-Control: no-cache' -sL \"{{templateUrl}}/{{FILE}}\" > \"$TMPFILE\""
      rm -f "$TMPFILE"
      exit 1
    fi
  else
    echo "Retreiving a template file copy from:"
    echo "  {{templatePath}}/{{FILE}}"
    if [ -f "{{templatePath}}/{{FILE}}" ]; then
      cp "{{templatePath}}/{{FILE}}" "$TMPFILE"
    else
      echo "Unable to find the requested template file at {{templatePath}}/{{FILE}}"
      exit 1
    fi
  fi

  echo
  echo "Moving the template file copy into place and setting file permissions to 0644"
  mv -f "$TMPFILE" "{{FILE}}"
  chmod 0644 "{{FILE}}"

  echo
  echo "Git adding file:"
  echo "  {{FILE}}"
  git add {{FILE}}

# Diff against cardano-parts template
template-diff FILE *ARGS:
  #!/usr/bin/env bash
  set -euo pipefail
  if ! [ -f "{{FILE}}" ]; then
    FILE="<(echo '')"
  else
    FILE="{{FILE}}"
  fi

  if [ "{{templatePath}}" = "no-path-given" ]; then
    SRC_FILE="<(curl -H 'Cache-Control: no-cache' -sL \"{{templateUrl}}/{{FILE}}\")"
    SRC_NAME="{{templateUrl}}/{{FILE}}"
  else
    SRC_FILE="{{templatePath}}/{{FILE}}"
    SRC_NAME="$SRC_FILE"
  fi

  eval "icdiff -L {{FILE}} -L \"$SRC_NAME\" {{ARGS}} $FILE $SRC_FILE"

# Patch against cardano-parts template
template-patch FILE:
  #!/usr/bin/env bash
  set -euo pipefail
  if git status --porcelain "{{FILE}}" | grep -q "{{FILE}}"; then
    echo "Git file {{FILE}} is dirty.  Please revert or commit changes to clean state and try again."
    exit 1
  fi

  if [ "{{templatePath}}" = "no-path-given" ]; then
    SRC_FILE="<(curl -H 'Cache-Control: no-cache' -sL \"{{templateUrl}}/{{FILE}}\")"
  else
    SRC_FILE="{{templatePath}}/{{FILE}}"
  fi

  PATCH_FILE=$(eval "diff -Naru \"{{FILE}}\" $SRC_FILE || true")
  patch "{{FILE}}" < <(echo "$PATCH_FILE")
  git add -p "{{FILE}}"

# Batch pull cardano-parts template changes into this project: curate a file list, then copy new files and pairwise-diff the rest
template-to-project TEMPLATE=templatePath *ARGS:
  nu scripts/template-to-project.nu "{{TEMPLATE}}" {{ARGS}}

# Run tofu for bootstrap, cluster or grafana workspace
tofu *ARGS:
  #!/usr/bin/env bash
  set -euo pipefail
  IGREEN='\033[1;92m'
  IRED='\033[1;91m'
  NC='\033[0m'
  SOPS=("sops" "--input-type" "binary" "--output-type" "binary" "--decrypt")

  read -r -a ARGS <<< "{{ARGS}}"
  if [[ ${ARGS[0]:-} =~ bootstrap|cluster|grafana ]]; then
    WORKSPACE="${ARGS[0]}"
    ARGS=("${ARGS[@]:1}")
  else
    WORKSPACE="cluster"
  fi

  unset VAR_FILE
  if [ -s "secrets/tf/$WORKSPACE.tfvars" ]; then
    VAR_FILE="secrets/tf/$WORKSPACE.tfvars"
  fi

  echo -e "Running tofu in the ${IGREEN}$WORKSPACE${NC} workspace..."
  rm --force terraform.tf.json
  nix build ".#opentofu.$WORKSPACE" --out-link terraform.tf.json

  tofu init -reconfigure
  tofu workspace select -or-create "$WORKSPACE"
  tofu "${ARGS[@]:0:1}" ${VAR_FILE:+-var-file=<("${SOPS[@]}" "$VAR_FILE")} "${ARGS[@]:1}"

# Truncate a select chain after slot
truncate-chain ENV SLOT LEDGER_TYPE="in-mem":
  #!/usr/bin/env bash
  set -euo pipefail
  [ -n "${DEBUG:-}" ] && set -x
  {{stateDir}}

  if ! [[ "{{ENV}}" =~ ^mainnet$|^preprod$|^preview$|^dijkstra$|^sanchonet$ ]]; then
    echo "Error: only node environments for mainnet, preprod, preview, dijkstra and sanchonet are supported for truncate-chain recipe"
    exit 1
  fi

  if ! [ -d "$STATEDIR/db-{{ENV}}/node" ]; then
    echo "Error: no chain state appears to exist for {{ENV}} at: $STATEDIR/db-{{ENV}}/node"
    exit 1
  fi

  source scripts/bash-fns.sh
  set_cardano_tools "{{ENV}}"

  echo "Truncating cardano-node chain for envrionment {{ENV}} to slot {{SLOT}}"
  just stop-node "{{ENV}}"
  mkdir -p "$STATEDIR"

  DB=(
    "--db" "$STATEDIR/db-{{ENV}}/node/"
  )

  CFG=(
    "--config" "$STATEDIR/config/{{ENV}}/config.json"
  )

  TRUNC_ARGS=(
    "${DB[@]}"
    "${CFG[@]}"
    "--truncate-after-slot" "{{SLOT}}"
  )

  SYNTH_ARGS=(
    "${DB[@]}"
    "--{{LEDGER_TYPE}}"
    "${CFG[@]}"
  )

  nix run .#job-gen-env-config &> /dev/null
  configs=environments
  if [[ "${UNSTABLE_LIB:-$CARDANO_DEFAULT_UNSTABLE_LIB}" == true ]]; then
    configs=environments-pre
  fi
  cp "result/$configs/config/{{ENV}}/"* "$STATEDIR/config/{{ENV}}/"
  chmod -R +w "$STATEDIR/config/{{ENV}}/"

  "db-truncater$CARDANO_BIN_SUFFIX" "${TRUNC_ARGS[@]}"

  echo "Truncation finished."
  echo "Analyzing to confirm truncation.  This may take some time..."
  "db-analyser$CARDANO_BIN_SUFFIX" "${SYNTH_ARGS[@]}"

  echo
  echo "Note that db-truncater does not produce exact results."
  echo "If the chain is still longer then you want, try reducing the truncation slot more."

# Update cluster ips from tofu
update-ips:
  #!/usr/bin/env nu
  nix build ".#opentofu.cluster" --out-link terraform.tf.json
  tofu init -reconfigure
  tofu workspace select -or-create cluster

  let nonNixosMachines = {{nonNixosMachines}}

  print "\n"
  let nixosNodeCount = nix eval .#nixosConfigurations --raw --apply 'let f = x: toString (builtins.length (builtins.attrNames x)); in f'

  let tofuJson = (tofu show -json | from json)

  let eipRecords = ($tofuJson
    | get values.root_module.resources
    | where type == "aws_eip"
  )

  let instanceRecords = ($tofuJson
    | get values.root_module.resources
    | where type == "aws_instance"
  )

  let eipTable = ($eipRecords
    | select name values.private_ip values.public_ip
    | rename name private_ipv4 public_ipv4
  )

  let instanceTable = ($instanceRecords
    | select name values.ipv6_addresses
    | rename name public_ipv6
    | update public_ipv6 {|row| if ($row.public_ipv6 | is-not-empty) {$row.public_ipv6.0} else {null}}
  )

  let ipTable = ($instanceTable
    | insert private_ipv4 {|row| $eipTable | where name == $row.name | get -o 0.private_ipv4}
    | insert public_ipv4 {|row| $eipTable | where name == $row.name | get -o 0.public_ipv4}
  )

  ($ipTable
  | reduce --fold ["
    let
      all = {
    "]
    {|machine, acc|
      # Always emit the attr, empty when aws assigned no ip of that type.
      # Consumers which read the raw ips attrset rather than the ip-module
      # options otherwise fail on the absent attr for unrelated machines.
      let field = {|name|
        let v = $in | default ""
        $'($name) = "($v)";'
      }
      $acc | append $"
        ($machine.name) = {
          ($machine.private_ipv4 | do $field privateIpv4)
          ($machine.public_ipv4 | do $field publicIpv4)
          ($machine.public_ipv6 | do $field publicIpv6)
        };
      "
    }
  | append "
      };
    in {
      flake.nixosModules.ips = all;
      flake.nixosModules.ip-module = {
        name,
        lib,
        ...
      }: {
        options.ips = {
          privateIpv4 = lib.mkOption {
            type = lib.types.str;
            default = all.${name}.privateIpv4 or "";
          };
          publicIpv4 = lib.mkOption {
            type = lib.types.str;
            default = all.${name}.publicIpv4 or "";
          };
          publicIpv6 = lib.mkOption {
            type = lib.types.str;
            default = all.${name}.publicIpv6 or "";
          };
        };
      };
    }
    "
  | str join "\n"
  | alejandra --quiet -
  | save --force flake/nixosModules/ips-DONT-COMMIT.nix
  )

  # This is required for flake builds to find the nix module.
  # The pre-push git hook will complain if this file has been committed accidently.
  git add --intent-to-add flake/nixosModules/ips-DONT-COMMIT.nix

  let machineCount = ($ipTable | length)
  let nonNixosMachineCount = ($nonNixosMachines | length)

  print $"Processing ip information for ($nixosNodeCount) nixos machine\(s) and ($nonNixosMachineCount) non-nixos machine\(s)..."
  print $"Ips were written for a machine count of: ($machineCount)"

  if $nixosNodeCount != ($machineCount | $in - $nonNixosMachineCount | into string) {
    print "\n"
    print $"(ansi bg_red)WARNING:(ansi reset) There are ($nixosNodeCount) nixos machine configurations but ($machineCount | $in - $nonNixosMachineCount) ip nixos record sets were written."
    print "\n"
  }

  print "Ips have been written to: flake/nixosModules/ips-DONT-COMMIT.nix"
  print "Obviously, don't commit this file."

# Generate example ip-module code
update-ips-example:
  #!/usr/bin/env bash
  set -euo pipefail
  echo "The following code example shows the expected struct of the \"ips\" and \"ip-module\" nixosModules."
  echo "This may be used as a template if a custom flake/nixosModules/ips-DONT-COMMIT.nix file"
  echo "needs to be created and managed manually, for example, in a non-aws environment."
  echo
  echo "Note that the line ordering of privateIpv4, publicIpv4, publicIpv6 matters!"
  echo
  echo "---"
  echo
  cat <<"EOF"
  let
    all = {
      machine-example-1 = {
        privateIpv4 = "172.16.0.1";
        publicIpv4 = "1.2.3.4";
        publicIpv6 = "ff00::01";
      };

      machine-example-2 = {
        privateIpv4 = "172.16.0.2";
        publicIpv4 = "1.2.3.5";
      };
    };
  in {
    flake.nixosModules.ips = all;
    flake.nixosModules.ip-module = {
      name,
      lib,
      ...
    }: {
      options.ips = {
        privateIpv4 = lib.mkOption {
          type = lib.types.str;
          default = all.${name}.privateIpv4 or "";
        };
        publicIpv4 = lib.mkOption {
          type = lib.types.str;
          default = all.${name}.publicIpv4 or "";
        };
        publicIpv6 = lib.mkOption {
          type = lib.types.str;
          default = all.${name}.publicIpv6 or "";
        };
      };
    };
  }
  EOF
