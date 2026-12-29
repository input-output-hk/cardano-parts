{localFlake}: {flake-parts-lib, ...}: let
  inherit (flake-parts-lib) mkPerSystemOption;
in {
  options = {
    perSystem = mkPerSystemOption ({
      config,
      pkgs,
      lib,
      system,
      ...
    }: let
      inherit (pkgs) runCommand writeShellApplication;
      inherit (cfgPkgs) cardano-address;
      inherit (opsLib) generateStaticHTMLConfigs;

      cardanoLib = localFlake.cardano-parts.pkgs.special.cardanoLib system;
      cardanoLibNg = localFlake.cardano-parts.pkgs.special.cardanoLibNg system;
      opsLib = localFlake.cardano-parts.lib.opsLib pkgs;

      networks = localFlake.cardano-parts.lib.environmentDefaults;
      environmentDefaults = opsLib.mkEnvironmentDefaults networks "ENV";
      cfgPkgs = config.cardano-parts.pkgs;
      stdPkgs = with pkgs; [age coreutils fd jq moreutils sops];

      # To support searching for sops config files from the target path rather than cwd up,
      # implement a userland solution until natively sops supported.
      #
      # This enables $NO_DEPLOY_DIR to be separate from the default $STAKE_POOL_DIR/no-deploy default location.
      # Ref: https://github.com/getsops/sops/issues/242#issuecomment-999809670
      secretsFns = ''
        function sops_config {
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
          [ -n "''${SHOPTS//[^x]/}" ] && set -x
        }

        function decrypt_check {
          local FILE="$1"

          if [ "''${USE_DECRYPTION:-false}" = "true" ]; then
            if jq -e 'has("sops") and has("data") and (.data | startswith("ENC["))' &> /dev/null < "$FILE"; then
              echo -n "<(sops --config $(sops_config "$FILE") --input-type binary --output-type binary --decrypt $FILE)"
            else
              echo "warning: file \"$FILE\" appears to not be encrypted, skipping decryption" >&2
              echo -n "$FILE"
            fi
          else
            echo -n "$FILE"
          fi
        }

        function encrypt_check {
          local FILE="$1"

          if [ "''${USE_ENCRYPTION:-false}" = "true" ]; then
            if ! [ -L "$FILE" ]; then
              if ! jq -e 'has("sops") and has("data") and (.data | startswith("ENC["))' &> /dev/null < "$FILE"; then
                echo "encrypting: file $FILE"
                sops --config "$(sops_config "$FILE")" --input-type binary --output-type binary --encrypt "$FILE" | sponge "$FILE"
              else
                echo "warning: file \"$FILE\" appears to already be binary encrypted, skipping encryption"
              fi
            else
              echo "warning: file \"$FILE\" appears to to be a symlink, skipping"
            fi
          fi
        }

        export -f encrypt_check
        export -f sops_config
      '';

      selectCardanoCli = ''
        # Inputs:
        #   [$ERA_CMD]
        #   [$UNSTABLE]
        #   [$USE_SHELL_BINS]

        if [ "''${USE_SHELL_BINS:-}" = "true" ]; then
          CARDANO_CLI_NO_ERA=("eval" "cardano-cli")
        elif [ "''${UNSTABLE:-''${CARDANO_DEFAULT_UNSTABLE:-false}}" = "true" ]; then
          CARDANO_CLI_NO_ERA=("eval" "${lib.getExe cfgPkgs.cardano-cli-ng}")
        else
          CARDANO_CLI_NO_ERA=("eval" "${lib.getExe cfgPkgs.cardano-cli}")
        fi

        # Some code paths may not use the era bundled cli
        # shellcheck disable=SC2034
        CARDANO_CLI=("''${CARDANO_CLI_NO_ERA[@]}" "''${ERA_CMD:+$ERA_CMD}")

        # The dijkstra era is not yet wired through the cardano-cli
        # `compatible` command group, but the top-level dijkstra era commands
        # work directly.  Similarly, `latest` still aliases conway, so
        # era-typed artifacts (certs, gov actions, votes, tx bodies) must be
        # created with the dijkstra era commands to match the node era.
        # shellcheck disable=SC2034
        if [ "''${ERA_CMD:-}" = "dijkstra" ]; then
          CARDANO_CLI_COMPAT=("''${CARDANO_CLI_NO_ERA[@]}" "dijkstra")
          CARDANO_CLI_LATEST=("''${CARDANO_CLI_NO_ERA[@]}" "dijkstra")
        else
          CARDANO_CLI_COMPAT=("''${CARDANO_CLI_NO_ERA[@]}" "compatible" "''${ERA_CMD:-alonzo}")
          CARDANO_CLI_LATEST=("''${CARDANO_CLI_NO_ERA[@]}" "latest")
        fi

        # Use a cardano-cli breaking change marker to handle version specific breaking changes
        if [ "$(printf "%s\n10.11.0.0" "$("''${CARDANO_CLI_NO_ERA[@]}" --version)" | sort -V | head -n 1)" = "10.11.0.0" ]; then
          # shellcheck disable=SC2034
          CARDANO_CLI_BREAKING="true"
        else
          # shellcheck disable=SC2034
          CARDANO_CLI_BREAKING="false"
        fi
      '';

      # cardano-api has shipped the BLS TextEnvelope type under two spellings,
      # `...BLS-Signature-Minimal-Signature-Size` and the misspelt
      # `...BLS-Signature-Mininimal-Signature-Size`, and which one a cli writes
      # varies by build rather than by version. A key generated under one
      # spelling is rejected by the other at pool registration with:
      #
      #   TextEnvelope type error: Expected: BlsSigningKey_...Minimal...
      #                            Actual:   BlsSigningKey_...Mininimal...
      #
      # so BLS keys silently stop working across a cli bump. The cli in use is
      # probed once for the spelling it writes, then two functions apply it:
      #
      #   bls_envelope_normalize  rewrites the type in the key file itself, so
      #                           every later consumer agrees. A sops key is
      #                           piped decrypt -> jq -> encrypt and stays
      #                           encrypted throughout, no plaintext copy lands
      #                           on disk.
      #   bls_key_arg             hands the cert command a corrected view of the
      #                           key through a process substitution, without
      #                           touching the file. A fallback for when the
      #                           rewrite cannot run, for example with no sops
      #                           key to re-encrypt with.
      #
      # Only the type string ever changes, the key material is untouched, so
      # nothing has to be regenerated. The target spelling follows the cli in
      # use rather than a fixed value, since cardano-api still ships both, so
      # switching cli flips the file back on the next run.
      blsFns = ''
        BLS_TYPE_SUFFIX=""

        function bls_type_suffix {
          # Inputs:
          #   $CARDANO_CLI_LATEST
          # Echo the envelope suffix this cli writes, empty if it cannot
          # generate BLS keys at all. Probed once per job run.
          local PROBE

          if [ -z "$BLS_TYPE_SUFFIX" ]; then
            PROBE=$(mktemp -d)
            if "''${CARDANO_CLI_LATEST[@]}" node key-gen-BLS \
              --signing-key-file "$PROBE/probe.skey" \
              --verification-key-file "$PROBE/probe.vkey" &> /dev/null; then
              BLS_TYPE_SUFFIX=$(jq -r '.type' "$PROBE/probe.skey" 2> /dev/null | sed 's/^BlsSigningKey_//' || echo "")
            fi
            rm -rf "$PROBE"
          fi

          echo -n "$BLS_TYPE_SUFFIX"
        }

        function bls_key_arg {
          # Inputs:
          #   $1 (BLS skey or vkey path)
          #   $CARDANO_CLI_LATEST
          #   [$USE_DECRYPTION]
          # Echo a path, or a process substitution, that the cli can read with
          # the envelope type spelled the way this cli expects. Use in place of
          # decrypt_check for BLS keys. Falls back to decrypt_check untouched if
          # the cli cannot be probed.
          local FILE="$1" SRC SUFFIX PREFIX

          SRC=$(decrypt_check "$FILE")
          SUFFIX=$(bls_type_suffix)

          if [ -z "$SUFFIX" ]; then
            echo -n "$SRC"
            return 0
          fi

          case "$FILE" in
            *.vkey) PREFIX="BlsVerificationKey_" ;;
            *) PREFIX="BlsSigningKey_" ;;
          esac

          # $SRC is left unquoted on purpose: it may itself be a `<(sops ...)`
          # substitution, which has to stay unquoted to be expanded by the eval.
          echo -n "<(jq --arg t \"$PREFIX$SUFFIX\" '.type = \$t' $SRC)"
        }

        function bls_envelope_normalize {
          # Inputs:
          #   $1 (BLS skey or vkey path)
          #   $CARDANO_CLI_LATEST
          # Rewrite the envelope type in the key file itself, so consumers other
          # than the cert command below see the same spelling. A sops key is
          # piped decrypt -> jq -> encrypt and stays encrypted throughout, so no
          # plaintext copy lands on disk. Only .type changes, cborHex and
          # description are carried through untouched.
          #
          # The deployed skey is read by the block producer at runtime and was
          # not tested against a mismatched spelling, so whether the node is as
          # strict as the cli here is unconfirmed.
          local FILE="$1" SUFFIX PREFIX WANT HAVE CFG ENCRYPTED

          [ -f "$FILE" ] || return 0
          SUFFIX=$(bls_type_suffix)
          [ -n "$SUFFIX" ] || return 0

          if jq -e 'has("sops")' &> /dev/null < "$FILE"; then
            ENCRYPTED=true
            CFG=$(sops_config "$FILE")
            HAVE=$(sops --config "$CFG" --input-type binary --output-type binary --decrypt "$FILE" 2> /dev/null \
                   | jq -r '.type // ""' 2> /dev/null || echo "")
          else
            ENCRYPTED=false
            HAVE=$(jq -r '.type // ""' "$FILE" 2> /dev/null || echo "")
          fi

          case "$HAVE" in
            BlsSigningKey_*) PREFIX="BlsSigningKey_" ;;
            BlsVerificationKey_*) PREFIX="BlsVerificationKey_" ;;
            *) return 0 ;;
          esac

          WANT="$PREFIX$SUFFIX"
          [ "$HAVE" != "$WANT" ] || return 0

          echo "Relabelling BLS envelope type in \"$FILE\""
          echo "  from: $HAVE"
          echo "  to:   $WANT"

          if [ "$ENCRYPTED" = "true" ]; then
            sops --config "$CFG" --input-type binary --output-type binary --decrypt "$FILE" \
              | jq --arg t "$WANT" '.type = $t' \
              | sops --config "$CFG" --input-type binary --output-type binary --filename-override "$FILE" --encrypt /dev/stdin \
              | sponge "$FILE"
          else
            jq --arg t "$WANT" '.type = $t' "$FILE" | sponge "$FILE"
          fi
        }
      '';

      updateProposalTemplate = ''
        # Inputs:
        #   [$DEBUG]
        #   [$EPOCH]
        #   [$ERA] (deprecated `--$ERA-era` flag)
        #   [$ERA_CMD]
        #   [$FEE]
        #   $KEY_DIR
        #   $NUM_GENESIS_KEYS
        #   $PAYMENT_KEY
        #   $PROPOSAL_ARGS
        #   [$SUBMIT_TX]
        #   $TESTNET_MAGIC
        #   [$UNSTABLE]
        #   [$USE_DECRYPTION]
        #   [$USE_SHELL_BINS]
        #   [$UTXO]

        if [ -z "''${FEE:-}" ]; then
          echo "Fee for update proposal tx is defaulting to 500000 lovelace"
          FEE="500000"
        fi

        CHANGE_ADDRESS=$(
          "''${CARDANO_CLI_NO_ERA[@]}" latest address build \
            --payment-verification-key-file "$(decrypt_check "$PAYMENT_KEY".vkey)" \
            --testnet-magic "$TESTNET_MAGIC"
        )

        if [ -z "''${UTXO:-}" ]; then
          UTXO=$(
            "''${CARDANO_CLI_NO_ERA[@]}" latest query utxo \
              --address "$CHANGE_ADDRESS" \
              --testnet-magic "$TESTNET_MAGIC" \
              --out-file /dev/stdout \
            | jq -r --arg fee "$FEE" 'to_entries
              |
                [
                  sort_by(.value.value.lovelace)[]
                    | select(.value.value.lovelace > ($fee | tonumber))
                    | {"txin": .key, "address": .value.address, "amount": .value.value.lovelace}
                ]
              [0]'
          )
        fi

        TXIN=$(jq -r '.txin' <<< "$UTXO")
        TXVAL=$(jq -r '.amount' <<< "$UTXO")
        CHANGE=$((TXVAL - FEE))

        if [ -z "''${EPOCH:-}" ]; then
          EPOCH=$(
            "''${CARDANO_CLI_NO_ERA[@]}" latest query tip \
              --testnet-magic "$TESTNET_MAGIC" \
            | jq .epoch
          )
        fi

        echo "$TXIN" > /dev/null
        PROPOSAL_KEY_ARGS=()
        SIGNING_ARGS=()

        for ((i=0; i < NUM_GENESIS_KEYS; i++)); do
          PROPOSAL_KEY_ARGS+=("--genesis-verification-key-file" "$(decrypt_check "$KEY_DIR/genesis-keys/shelley.00$i.vkey")")
          SIGNING_ARGS+=("--signing-key-file" "$(decrypt_check "$KEY_DIR/delegate-keys/shelley.00$i.skey")")
        done

        function create_proposal {
          TARGET_EPOCH="$1"

          if [ "$CARDANO_CLI_BREAKING" = "true" ]; then
            "''${CARDANO_CLI_COMPAT[@]}" governance action create-protocol-parameters-update \
              --epoch "$TARGET_EPOCH" \
              "''${PROPOSAL_ARGS[@]}" \
              "''${PROPOSAL_KEY_ARGS[@]}" \
              --out-file update.proposal
          else
            "''${CARDANO_CLI_NO_ERA[@]}" legacy governance create-update-proposal \
              --epoch "$TARGET_EPOCH" \
              "''${PROPOSAL_ARGS[@]}" \
              "''${PROPOSAL_KEY_ARGS[@]}" \
              --out-file update.proposal
          fi

          "''${CARDANO_CLI_COMPAT[@]}" transaction signed-transaction \
            --tx-in "$TXIN" \
            --tx-out "$CHANGE_ADDRESS+$CHANGE" \
            --fee "$FEE" \
            --update-proposal-file update.proposal \
            --signing-key-file "$(decrypt_check "$PAYMENT_KEY".skey)" \
            "''${SIGNING_ARGS[@]}" \
            --out-file tx-proposal.txsigned
        }

        create_proposal "$EPOCH"

        if [ "''${SUBMIT_TX:-true}" = "true" ]; then
          if ! "''${CARDANO_CLI_NO_ERA[@]}" latest transaction submit --testnet-magic "$TESTNET_MAGIC" --tx-file tx-proposal.txsigned; then
            create_proposal $((EPOCH + 1))
            "''${CARDANO_CLI_NO_ERA[@]}" latest transaction submit --testnet-magic "$TESTNET_MAGIC" --tx-file tx-proposal.txsigned
          fi
        fi
      '';

      envCfgs = cardanoLib: generateStaticHTMLConfigs pkgs cardanoLib cardanoLib.environments;
    in {
      config.packages = {
        job-gen-env-config = let
          configDir = runCommand "configDir" {} ''
            mkdir -p $out
            cp -r ${envCfgs cardanoLib} $out/environments
            cp -r ${envCfgs cardanoLibNg} $out/environments-pre

            chmod +w $out/{environments,environments-pre}/config
          '';
        in
          writeShellApplication {
            name = "job-gen-custom-node-config";
            runtimeInputs = stdPkgs;
            text = ''
              # Inputs:
              #   [$DEBUG]

              [ -n "''${DEBUG:-}" ] && set -x

              ln -sfn ${configDir} result
              echo "Release and pre-release environment configs can be found in result/"
            '';
          };

        job-gen-custom-node-config = writeShellApplication {
          name = "job-gen-custom-node-config";
          runtimeInputs = stdPkgs;
          text = ''
            # Inputs:
            #   [$CC_DIR]
            #   [$CC_EPOCH]
            #   [$DEBUG]
            #   [$ENV]
            #   [$ERA_CMD]
            #   [$GENESIS_DIR]
            #   [$NUM_GENESIS_KEYS]
            #   [$SECURITY_PARAM]
            #   [$SLOT_LENGTH]
            #   [$START_TIME]
            #   [$TEMPLATE_DIR]
            #   [$TESTNET_MAGIC]
            #   [$UNSTABLE]
            #   [$UNSTABLE_LIB]
            #   [$USE_ENCRYPTION]
            #   [$USE_SHELL_BINS]

            [ -n "''${DEBUG:-}" ] && set -x

            export START_TIME=''${START_TIME:-$(date --utc +"%Y-%m-%dT%H:%M:%SZ" --date " now +30 min")}
            export SLOT_LENGTH=''${SLOT_LENGTH:-1000}
            export SECURITY_PARAM=''${SECURITY_PARAM:-36}
            export NUM_CC_KEYS=''${NUM_CC_KEYS:-1}
            export NUM_GENESIS_KEYS=''${NUM_GENESIS_KEYS:-3}
            export TESTNET_MAGIC=''${TESTNET_MAGIC:-42}
            export GENESIS_DIR=''${GENESIS_DIR:-"./workbench/custom"}
            export CC_DIR=''${CC_DIR:-"./workbench/custom/envs/custom/cc-keys"}
            export CC_EPOCH=''${CC_EPOCH:-1000000}

            ${environmentDefaults}
            if [ "''${UNSTABLE_LIB:-''${CARDANO_DEFAULT_UNSTABLE_LIB:-false}}" = "true" ]; then
              export TEMPLATE_DIR=''${TEMPLATE_DIR:-"${localFlake.inputs.iohk-nix-ng}/cardano-lib/testnet-template"}
              echo "$TEMPLATE_DIR"
            else
              export TEMPLATE_DIR=''${TEMPLATE_DIR:-"${localFlake.inputs.iohk-nix}/cardano-lib/testnet-template"}
            fi

            ${secretsFns}
            ${selectCardanoCli}

            ENV="''${ENV:-custom}"

            mkdir -p "$GENESIS_DIR"
            "''${CARDANO_CLI_NO_ERA[@]}" legacy genesis create-cardano --conway-era \
              --genesis-dir "$GENESIS_DIR" \
              --gen-genesis-keys "$NUM_GENESIS_KEYS" \
              --gen-utxo-keys 1 \
              --supply 30000000000000000 \
              --testnet-magic "$TESTNET_MAGIC" \
              --slot-coefficient 0.05 \
              --byron-template "$TEMPLATE_DIR/byron.json" \
              --shelley-template "$TEMPLATE_DIR/shelley.json" \
              --alonzo-template "$TEMPLATE_DIR/alonzo.json" \
              --conway-template "$TEMPLATE_DIR/conway.json" \
              --node-config-template "$TEMPLATE_DIR/config.json" \
              --security-param "$SECURITY_PARAM" \
              --slot-length "$SLOT_LENGTH" \
              --start-time "$START_TIME"

            # TODO remove when genesis generator outputs non-extended-key format
            pushd "$GENESIS_DIR/genesis-keys" &> /dev/null
              for ((i=0; i < "$NUM_GENESIS_KEYS"; i++)); do
                mv shelley.00"$i".vkey shelley.00"$i".vkey-ext
                "''${CARDANO_CLI_NO_ERA[@]}" latest key non-extended-key \
                  --extended-verification-key-file shelley.00"$i".vkey-ext \
                  --verification-key-file shelley.00"$i".vkey
              done
            popd &> /dev/null

            pushd "$GENESIS_DIR/delegate-keys" &> /dev/null
              (for ((i=0; i < "$NUM_GENESIS_KEYS"; i++)); do
                cat shelley.00"$i".{opcert.json,vrf.skey,kes.skey} | jq -s
              done) | jq -s > bulk.creds.bft.json
              chmod 0600 bulk.creds.bft.json
            popd &> /dev/null

            cp "$TEMPLATE_DIR/topology-empty-p2p.json" "$GENESIS_DIR/topology.json"

            "''${CARDANO_CLI_NO_ERA[@]}" latest address key-gen \
              --signing-key-file "$GENESIS_DIR/utxo-keys/rich-utxo.skey" \
              --verification-key-file "$GENESIS_DIR/utxo-keys/rich-utxo.vkey"

            "''${CARDANO_CLI_NO_ERA[@]}" latest address build \
              --payment-verification-key-file "$GENESIS_DIR/utxo-keys/rich-utxo.vkey" \
              --testnet-magic "$TESTNET_MAGIC" \
              > "$GENESIS_DIR/utxo-keys/rich-utxo.addr"
              chmod 0600 "$GENESIS_DIR/utxo-keys/rich-utxo.addr"

            JSON_UPDATES=$( (for i in $(seq 1 "$NUM_CC_KEYS"); do
              echo "{\"keyHash-$(cardano-cli latest governance committee key-hash --verification-key-file "$CC_DIR/cc-$i-cold.vkey")\": $CC_EPOCH}"
            done) | jq -s add)

            jq --sort-keys \
              --argjson jsonUpdates "$JSON_UPDATES" \
              '.committee.members = $jsonUpdates' \
              < "$GENESIS_DIR/conway-genesis.json" \
              | sponge "$GENESIS_DIR/conway-genesis.json"

            # Calculate genesis hashes and inject them into the node config file
            HASH_BYRON=$("''${CARDANO_CLI_NO_ERA[@]}" byron genesis print-genesis-hash --genesis-json "$GENESIS_DIR/byron-genesis.json")
            HASH_SHELLEY=$("''${CARDANO_CLI_NO_ERA[@]}" legacy genesis hash --genesis "$GENESIS_DIR/shelley-genesis.json")
            HASH_ALONZO=$("''${CARDANO_CLI_NO_ERA[@]}" legacy genesis hash --genesis "$GENESIS_DIR/alonzo-genesis.json")
            HASH_CONWAY=$("''${CARDANO_CLI_NO_ERA[@]}" legacy genesis hash --genesis "$GENESIS_DIR/conway-genesis.json")
            jq --sort-keys \
              --arg hashByron "$HASH_BYRON" \
              --arg hashShelley "$HASH_SHELLEY" \
              --arg hashAlonzo "$HASH_ALONZO" \
              --arg hashConway "$HASH_CONWAY" \
              '. += {
                ByronGenesisHash: $hashByron,
                ShelleyGenesisHash: $hashShelley,
                AlonzoGenesisHash: $hashAlonzo,
                ConwayGenesisHash: $hashConway
              }' \
              < "$GENESIS_DIR/node-config.json" \
              | sponge "$GENESIS_DIR/node-config.json"

            # Shape the genesis output directory to match secrets layout expected
            # by cardano-parts for environments and groups. This makes for easier
            # import of new environment secrets.
            pushd "$GENESIS_DIR" &> /dev/null
              mkdir -p envs/"$ENV" rundir
              mv delegate-keys envs/"$ENV"/
              mv genesis-keys envs/"$ENV"/
              mv utxo-keys envs/"$ENV"/
              mv node-config.json ./*-genesis.json topology.json rundir/
            popd &> /dev/null

            fd --type file . "$GENESIS_DIR/envs/$ENV"/ --exec bash -c 'encrypt_check {}'
          '';
        };

        job-gen-custom-node-config-data = writeShellApplication {
          name = "job-gen-custom-node-config-data";
          runtimeInputs = stdPkgs;
          text = ''
            # Inputs:
            #   [$CC_DIR]
            #   [$DEBUG]
            #   [$ENV]
            #   [$ERA_CMD]
            #   [$GENESIS_DIR]
            #   [$INITIAL_FUNDS]
            #   [$MAX_SUPPLY]
            #   [$NUM_CC_KEYS]
            #   [$NUM_GENESIS_KEYS]
            #   [$SECURITY_PARAM]
            #   [$SLOT_LENGTH]
            #   [$START_TIME]
            #   [$TEMPLATE_DIR]
            #   [$TESTNET_MAGIC]
            #   [$UNSTABLE]
            #   [$UNSTABLE_LIB]
            #   [$USE_ENCRYPTION]
            #   [$USE_SHELL_BINS]

            [ -n "''${DEBUG:-}" ] && set -x

            export START_TIME=''${START_TIME:-$(date --utc +"%Y-%m-%dT%H:%M:%SZ" --date " now +30 min")}
            export SLOT_LENGTH=''${SLOT_LENGTH:-1000}
            export SECURITY_PARAM=''${SECURITY_PARAM:-36}
            export NUM_CC_KEYS=''${NUM_CC_KEYS:-1}
            export NUM_GENESIS_KEYS=''${NUM_GENESIS_KEYS:-3}
            export TESTNET_MAGIC=''${TESTNET_MAGIC:-42}
            export GENESIS_DIR=''${GENESIS_DIR:-"./workbench/custom"}
            export CC_DIR=''${CC_DIR:-"./workbench/custom/envs/custom/cc-keys"}

            ${environmentDefaults}
            if [ "''${UNSTABLE_LIB:-''${CARDANO_DEFAULT_UNSTABLE_LIB:-false}}" = "true" ]; then
              export TEMPLATE_DIR=''${TEMPLATE_DIR:-"${localFlake.inputs.iohk-nix-ng}/cardano-lib/testnet-template"}
            else
              export TEMPLATE_DIR=''${TEMPLATE_DIR:-"${localFlake.inputs.iohk-nix}/cardano-lib/testnet-template"}
            fi

            ${secretsFns}
            ${selectCardanoCli}

            ENV="''${ENV:-custom}"
            ACTIVE_SLOTS_COEFF="0.050"
            EPOCH_LENGTH=$(perl -E "say ((10 * $SECURITY_PARAM) / $ACTIVE_SLOTS_COEFF)")
            SLOT_LENGTH_SEC=$(perl -E "say ($SLOT_LENGTH / 1000)")

            if [ -z "''${MAX_SUPPLY:-}" ]; then
              # cardano-cli throws an error if max supply is larger than this
              MAX_SUPPLY="45000000000000000"
            fi

            # Use the new create-testnet-data cli cmd
            mkdir -p "$GENESIS_DIR"
            "''${CARDANO_CLI[@]}" genesis create-testnet-data \
              --genesis-keys "$NUM_GENESIS_KEYS" \
              --utxo-keys 1 \
              --committee-keys "$NUM_CC_KEYS" \
              --total-supply "$MAX_SUPPLY" \
              --delegated-supply 0 \
              --testnet-magic "$TESTNET_MAGIC" \
              --spec-shelley "$TEMPLATE_DIR/shelley.json" \
              --spec-alonzo "$TEMPLATE_DIR/alonzo.json" \
              --spec-conway "$TEMPLATE_DIR/conway.json" \
              --start-time "$START_TIME" \
              --out-dir "$GENESIS_DIR"

            # If initial funds is explicitly declared for the rich key, set it here
            if [ -n "''${INITIAL_FUNDS:-}" ]; then
              jq ".initialFunds[.initialFunds | to_entries | sort_by(.value)[-1].key] |= $INITIAL_FUNDS" \
                < "$GENESIS_DIR/shelley-genesis.json" \
                | sponge "$GENESIS_DIR/shelley-genesis.json"
            fi

            # cardano-cli "$ERA_CMD" genesis create-testnet-data doesn't provide args for these
            jq --sort-keys \
              --argjson jsonUpdates "{
                \"activeSlotsCoeff\": $ACTIVE_SLOTS_COEFF,
                \"epochLength\": $EPOCH_LENGTH,
                \"securityParam\": $SECURITY_PARAM,
                \"slotLength\": $SLOT_LENGTH_SEC}" \
              '. += $jsonUpdates' \
              < "$GENESIS_DIR/shelley-genesis.json" \
              | sponge "$GENESIS_DIR/shelley-genesis.json"

            # Constitutional committee threshold will be set to 0 by default
            jq --sort-keys \
              --argjson jsonUpdates '{"numerator": 2, "denominator": 3}' \
              '.committee.threshold = $jsonUpdates' \
              < "$GENESIS_DIR/conway-genesis.json" \
              | sponge "$GENESIS_DIR/conway-genesis.json"

            # Obtain a base node config and topology
            cp "$TEMPLATE_DIR/config.json" "$GENESIS_DIR/node-config.json"
            cp "$TEMPLATE_DIR/topology-empty-p2p.json" "$GENESIS_DIR/topology.json"
            chmod +w "$GENESIS_DIR/node-config.json" "$GENESIS_DIR/topology.json"

            # Also prettify the other json files prior to hash calcs
            for i in byron-genesis alonzo-genesis conway-genesis topology; do
              jq --sort-keys < "$GENESIS_DIR/$i.json" | sponge "$GENESIS_DIR/$i.json"
            done

            # Calculate genesis hashes and inject them into the node config file
            HASH_BYRON=$("''${CARDANO_CLI_NO_ERA[@]}" byron genesis print-genesis-hash --genesis-json "$GENESIS_DIR/byron-genesis.json")
            HASH_SHELLEY=$("''${CARDANO_CLI[@]}" genesis hash --genesis "$GENESIS_DIR/shelley-genesis.json")
            HASH_ALONZO=$("''${CARDANO_CLI[@]}" genesis hash --genesis "$GENESIS_DIR/alonzo-genesis.json")
            HASH_CONWAY=$("''${CARDANO_CLI[@]}" genesis hash --genesis "$GENESIS_DIR/conway-genesis.json")
            jq --sort-keys \
              --arg hashByron "$HASH_BYRON" \
              --arg hashShelley "$HASH_SHELLEY" \
              --arg hashAlonzo "$HASH_ALONZO" \
              --arg hashConway "$HASH_CONWAY" \
              '. += {
                ByronGenesisHash: $hashByron,
                ShelleyGenesisHash: $hashShelley,
                AlonzoGenesisHash: $hashAlonzo,
                ConwayGenesisHash: $hashConway
              }' \
              < "$GENESIS_DIR/node-config.json" \
              | sponge "$GENESIS_DIR/node-config.json"

            # Remove unneeded readmes
            fd -e md . "$GENESIS_DIR" -x rm

            # Transform the genesis key subdirs into a create-cardano compatible layout
            pushd "$GENESIS_DIR/genesis-keys" &> /dev/null
              for ((i=0; i < "$NUM_GENESIS_KEYS"; i++)); do
                mv "genesis$((i + 1))/key.skey" "shelley.$(printf "%03d" "$i").skey"
                mv "genesis$((i + 1))/key.vkey" "shelley.$(printf "%03d" "$i").vkey"
                rmdir "genesis$((i + 1))/"
              done

              mv ../byron-gen-command/genesis-keys.000.key byron.000.key
              chmod 0600 byron.000.key
            popd &> /dev/null

            # Transform the delegate key subdirs into a create-cardano compatible layout
            pushd "$GENESIS_DIR/delegate-keys" &> /dev/null
              for ((i=0; i < "$NUM_GENESIS_KEYS"; i++)); do
                mv "delegate$((i + 1))/kes.skey" "shelley.$(printf "%03d" "$i").kes.skey"
                mv "delegate$((i + 1))/kes.vkey" "shelley.$(printf "%03d" "$i").kes.vkey"
                mv "delegate$((i + 1))/key.skey" "shelley.$(printf "%03d" "$i").skey"
                mv "delegate$((i + 1))/key.vkey" "shelley.$(printf "%03d" "$i").vkey"
                mv "delegate$((i + 1))/opcert.cert" "shelley.$(printf "%03d" "$i").opcert.json"
                mv "delegate$((i + 1))/opcert.counter" "shelley.$(printf "%03d" "$i").counter.json"
                mv "delegate$((i + 1))/vrf.skey" "shelley.$(printf "%03d" "$i").vrf.skey"
                mv "delegate$((i + 1))/vrf.vkey" "shelley.$(printf "%03d" "$i").vrf.vkey"
                rmdir "delegate$((i + 1))/"
              done

                mv ../byron-gen-command/delegate-keys.000.key byron.000.key
                mv ../byron-gen-command/delegation-cert.000.json byron.000.cert.json
                rmdir ../byron-gen-command/
                chmod 0600 byron.000.*
            popd &> /dev/null

            pushd "$GENESIS_DIR/cc-keys" &> /dev/null
              for ((i=0; i < "$NUM_CC_KEYS"; i++)); do
                mv "cc$((i + 1))/cc.cold.skey" "cc-$((i + 1))-cold.skey"
                mv "cc$((i + 1))/cc.cold.vkey" "cc-$((i + 1))-cold.vkey"
                mv "cc$((i + 1))/cc.hot.skey" "cc-$((i + 1))-hot.skey"
                mv "cc$((i + 1))/cc.hot.vkey" "cc-$((i + 1))-hot.vkey"
                rmdir "cc$((i + 1))/"
              done
            popd &> /dev/null

            # Transform the rich key into a create-cardano compatible layout
            mv "$GENESIS_DIR/utxo-keys/utxo1/utxo.skey" "$GENESIS_DIR/utxo-keys/rich-utxo.skey"
            mv "$GENESIS_DIR/utxo-keys/utxo1/utxo.vkey" "$GENESIS_DIR/utxo-keys/rich-utxo.vkey"
            rmdir "$GENESIS_DIR/utxo-keys/utxo1"

            # Determine and save the rich key address
            "''${CARDANO_CLI[@]}" address build \
              --payment-verification-key-file "$GENESIS_DIR/utxo-keys/rich-utxo.vkey" \
              --testnet-magic "$TESTNET_MAGIC" \
              > "$GENESIS_DIR/utxo-keys/rich-utxo.addr"
              chmod 0600 "$GENESIS_DIR/utxo-keys/rich-utxo.addr"

            # Generate a bft bulk credentials file
            pushd "$GENESIS_DIR/delegate-keys" &> /dev/null
              (for ((i=0; i < "$NUM_GENESIS_KEYS"; i++)); do
                cat shelley.00"$i".{opcert.json,vrf.skey,kes.skey} | jq -s
              done) | jq -s > bulk.creds.bft.json
              chmod 0600 bulk.creds.bft.json
            popd &> /dev/null

            # Shape the genesis output directory to match secrets layout expected
            # by cardano-parts for environments and groups. This makes for easier
            # import of new environment secrets.
            pushd "$GENESIS_DIR" &> /dev/null
              mkdir -p envs/"$ENV" rundir
              mv delegate-keys envs/"$ENV"/
              mv genesis-keys envs/"$ENV"/
              mv cc-keys envs/"$ENV"/
              mv utxo-keys envs/"$ENV"/
              mv node-config.json ./*-genesis.json topology.json rundir/
            popd &> /dev/null

            fd --type file . "$GENESIS_DIR/envs/$ENV"/ --exec bash -c 'encrypt_check {}'
          '';
        };

        job-gen-custom-node-config-data-ng = writeShellApplication {
          name = "job-gen-custom-node-config-data-ng";
          runtimeInputs = stdPkgs;
          text = ''
            # Inputs:
            #   [$CC_DIR]
            #   [$COMMITTEE_MAX_TERM_LENGTH]
            #   [$COMMITTEE_MIN_SIZE]
            #   [$COMMITTEE_THRESHOLD]
            #   [$CONSTITUTION_ANCHOR_DATAHASH]
            #   [$CONSTITUTION_ANCHOR_URL]
            #   [$CONSTITUTION_SCRIPT]
            #   [$DEBUG]
            #   [$ENV]
            #   [$ERA_CMD]
            #   [$GENESIS_DIR]
            #   [$INITIAL_FUNDS]
            #   [$MAX_SUPPLY]
            #   [$NUM_CC_KEYS]
            #   [$NUM_GENESIS_KEYS]
            #   [$PROTOCOL_VERSION_MAJOR]
            #   [$PROTOCOL_VERSION_MINOR]
            #   [$SECURITY_PARAM]
            #   [$SLOT_LENGTH]
            #   [$START_TIME]
            #   [$TEMPLATE_DIR]
            #   [$TESTNET_MAGIC]
            #   [$UNSTABLE]
            #   [$UNSTABLE_LIB]
            #   [$USE_ENCRYPTION]
            #   [$USE_SHELL_BINS]

            [ -n "''${DEBUG:-}" ] && set -x

            # Some conway related defaults are obtained from corresponding guardrails script limits:
            # https://github.com/IntersectMBO/plutus/blob/master/cardano-constitution/data/defaultConstitution.json
            export START_TIME=''${START_TIME:-$(date --utc +"%Y-%m-%dT%H:%M:%SZ" --date " now +30 min")}
            export SLOT_LENGTH=''${SLOT_LENGTH:-1000}
            export SECURITY_PARAM=''${SECURITY_PARAM:-36}
            export NUM_CC_KEYS=''${NUM_CC_KEYS:-3}
            export NUM_GENESIS_KEYS=''${NUM_GENESIS_KEYS:-3}
            export TESTNET_MAGIC=''${TESTNET_MAGIC:-42}
            export GENESIS_DIR=''${GENESIS_DIR:-"./workbench/custom"}
            export CC_DIR=''${CC_DIR:-"./workbench/custom/envs/custom/cc-keys"}
            export COMMITTEE_MAX_TERM_LENGTH=''${COMMITTEE_MAX_TERM_LENGTH:-293}
            export COMMITTEE_MIN_SIZE=''${COMMITTEE_MIN_SIZE:-$NUM_CC_KEYS}
            export COMMITTEE_THRESHOLD=''${COMMITTEE_THRESHOLD:-'{"numerator": 2, "denominator": 3}'}
            export CONSTITUTION_ANCHOR_DATAHASH=''${CONSTITUTION_ANCHOR_DATAHASH:-"0000000000000000000000000000000000000000000000000000000000000000"}
            export CONSTITUTION_ANCHOR_URL=''${CONSTITUTION_ANCHOR_URL:-""}

            ${environmentDefaults}
            if [ "''${UNSTABLE_LIB:-''${CARDANO_DEFAULT_UNSTABLE_LIB:-false}}" = "true" ]; then
              export TEMPLATE_DIR=''${TEMPLATE_DIR:-"${localFlake.inputs.iohk-nix-ng}/cardano-lib/testnet-template"}
            else
              export TEMPLATE_DIR=''${TEMPLATE_DIR:-"${localFlake.inputs.iohk-nix}/cardano-lib/testnet-template"}
            fi

            ${secretsFns}
            ${selectCardanoCli}

            ENV="''${ENV:-custom}"
            ACTIVE_SLOTS_COEFF="0.050"
            EPOCH_LENGTH=$(perl -E "say ((10 * $SECURITY_PARAM) / $ACTIVE_SLOTS_COEFF)")
            SLOT_LENGTH_SEC=$(perl -E "say ($SLOT_LENGTH / 1000)")
            SLOT_LENGTH_MS_BYRON=$(perl -E "say ($SLOT_LENGTH / $ACTIVE_SLOTS_COEFF)")
            GOV_ACTION_LIFETIME=$(perl -E "say (30/($EPOCH_LENGTH/86400))")

            # Maintain genesis available funds similar to prior testnets
            INITIAL_FUNDS=''${INITIAL_FUNDS:-30000000000000000}

            # Cardano-cli throws an error above this amount
            MAX_SUPPLY=''${MAX_SUPPLY:-45000000000000000}

            # Bootstrap stakepool delegation. Note that create-testnet-data
            # will only delegate a fraction of this.  However, the difference
            # is irrelevant as we typically retire the bootstrap stakepool
            # once our standard replacement stakepools are spun up.
            DELEGATED_SUPPLY=''${DELEGATED_SUPPLY:-1000000000}

            # Use the new create-testnet-data cli cmd.
            # One pool and delegator are required for the bootstrap pool.
            mkdir -p "$GENESIS_DIR"
            "''${CARDANO_CLI[@]}" genesis create-testnet-data \
              --genesis-keys "$NUM_GENESIS_KEYS" \
              --pools 1 \
              --stake-delegators 1 \
              --utxo-keys 1 \
              --committee-keys "$NUM_CC_KEYS" \
              --total-supply "$MAX_SUPPLY" \
              --delegated-supply "$DELEGATED_SUPPLY" \
              --testnet-magic "$TESTNET_MAGIC" \
              --spec-shelley "$TEMPLATE_DIR/shelley.json" \
              --spec-alonzo "$TEMPLATE_DIR/alonzo.json" \
              --spec-conway "$TEMPLATE_DIR/conway.json" \
              --start-time "$START_TIME" \
              --out-dir "$GENESIS_DIR"

            # Dijkstra does not yet have a spec arg available for
            # create-testnet-data, so explicitly copy ours until one is
            # available.
            cp "$TEMPLATE_DIR/dijkstra.json" "$GENESIS_DIR/dijkstra-genesis.json"

            # There is no create-testnet-data spec arg for byron yet, and no
            # corresponding byron cli options, so purge the auto-generated
            # non-avvm utxo manually.  A PR for create-testnet-data will soon
            # also update byron k param automatically to match the shelley
            # security parameter.
            jq --sort-keys \
              --arg slotLengthMsByron "$SLOT_LENGTH_MS_BYRON" \
              --argjson securityParam "$SECURITY_PARAM" \
              '. += {"nonAvvmBalances": {}}
               | . *= {
                "nonAvvmBalances": {},
                "blockVersionData": {"slotDuration": $slotLengthMsByron},
                "protocolConsts": {"k": $securityParam}
              }
              ' \
              < "$GENESIS_DIR/byron-genesis.json" \
              | sponge "$GENESIS_DIR/byron-genesis.json"

            # Since we remove the byron non-avvm utxo above, we
            # can also delete the corresponding byron delegator key
            # for the bootstrap pool.
            rm -vf "$GENESIS_DIR"/pools-keys/pool1/byron-*

            # Let's also move the bootstrap key files to a more recognizable dir name
            # and also merge the stake-delegators directory here.
            mv "$GENESIS_DIR/pools-keys/pool1" "$GENESIS_DIR/bootstrap-pool"
            mv "$GENESIS_DIR"/stake-delegators/delegator1/* "$GENESIS_DIR/bootstrap-pool/"
            rm -rvf "$GENESIS_DIR/pools-keys" "$GENESIS_DIR/stake-delegators"

            # For reference, create a payment address, stake address and rewards address files
            "''${CARDANO_CLI[@]}" address build \
              --payment-verification-key-file "$GENESIS_DIR/bootstrap-pool/payment.vkey" \
              --staking-verification-key-file "$GENESIS_DIR/bootstrap-pool/staking.vkey" \
              --testnet-magic "$TESTNET_MAGIC" \
            > "$GENESIS_DIR/bootstrap-pool/payment.addr"

            "''${CARDANO_CLI[@]}" stake-address build \
              --staking-verification-key-file "$GENESIS_DIR/bootstrap-pool/staking.vkey" \
              --testnet-magic "$TESTNET_MAGIC" \
            > "$GENESIS_DIR/bootstrap-pool/staking.addr"

            # By default the rewards go to the staking key; this key remains unregistered
            "''${CARDANO_CLI[@]}" stake-address build \
              --staking-verification-key-file "$GENESIS_DIR/bootstrap-pool/staking-reward.vkey" \
              --testnet-magic "$TESTNET_MAGIC" \
            > "$GENESIS_DIR/bootstrap-pool/staking-reward.addr"

            chmod 0600 "$GENESIS_DIR"/bootstrap-pool/*.addr

            # Generate a bootstrap pool bulk credentials file
            pushd "$GENESIS_DIR/bootstrap-pool" &> /dev/null
              cat opcert.cert vrf.skey kes.skey \
                | jq -s \
                | jq -s > bulk.creds.bootstrap.json
              chmod 0600 bulk.creds.bootstrap.json
            popd &> /dev/null

            # Set the initial funds explicitly declared for the rich key. cli
            # 11.1.0 moved funds to extraConfig.initialFunds.data, which the
            # ledger prefers over the legacy top-level initialFunds. Edit
            # whichever is populated so both cli versions work.
            jq "
              if ((.extraConfig.initialFunds.data // {}) | length) > 0
              then
                .extraConfig.initialFunds.data[
                  .extraConfig.initialFunds.data | to_entries | sort_by(.value)[-1].key
                ] |= $INITIAL_FUNDS
              else
                .initialFunds[
                  .initialFunds | to_entries | sort_by(.value)[-1].key
                ] |= $INITIAL_FUNDS
              end
            " \
              < "$GENESIS_DIR/shelley-genesis.json" \
              | sponge "$GENESIS_DIR/shelley-genesis.json"

            if [ -z "''${PROTOCOL_VERSION_MAJOR:-}" ]; then
              PROTOCOL_VERSION_MAJOR="9"
            fi

            if [ -z "''${PROTOCOL_VERSION_MINOR:-}" ]; then
              PROTOCOL_VERSION_MINOR="0"
            fi

            # cardano-cli "$ERA_CMD" genesis create-testnet-data doesn't provide args for these
            jq --sort-keys \
              --argjson jsonUpdates "{
                \"activeSlotsCoeff\": $ACTIVE_SLOTS_COEFF,
                \"epochLength\": $EPOCH_LENGTH,
                \"securityParam\": $SECURITY_PARAM,
                \"slotLength\": $SLOT_LENGTH_SEC}" \
                --argjson PROTOCOL_VERSION_MAJOR "$PROTOCOL_VERSION_MAJOR" \
                --argjson PROTOCOL_VERSION_MINOR "$PROTOCOL_VERSION_MINOR" \
              '. += $jsonUpdates | .protocolParams.protocolVersion = {"major": $PROTOCOL_VERSION_MAJOR, "minor": $PROTOCOL_VERSION_MINOR}' \
              < "$GENESIS_DIR/shelley-genesis.json" \
              | sponge "$GENESIS_DIR/shelley-genesis.json"

            jq --sort-keys \
              --argjson jsonUpdates "{
                \"committee\": {\"threshold\": $COMMITTEE_THRESHOLD},
                \"committeeMaxTermLength\": $COMMITTEE_MAX_TERM_LENGTH,
                \"committeeMinSize\": $COMMITTEE_MIN_SIZE,
                \"constitution\": {\"anchor\": {\"dataHash\": \"$CONSTITUTION_ANCHOR_DATAHASH\", \"url\": \"$CONSTITUTION_ANCHOR_URL\"}},
                \"govActionLifetime\": $GOV_ACTION_LIFETIME
              }" \
              --argjson committeeMaxTermLength "$COMMITTEE_MAX_TERM_LENGTH" \
              '. *= $jsonUpdates | .committee.members[] |= $committeeMaxTermLength' \
              < "$GENESIS_DIR/conway-genesis.json" \
              | sponge "$GENESIS_DIR/conway-genesis.json"

            if [ -n "''${CONSTITUTION_SCRIPT:-}" ]; then
              jq --sort-keys \
                --argjson jsonUpdates "{
                  \"constitution\": {\"script\": \"$CONSTITUTION_SCRIPT\"}
                }" \
                '. *= $jsonUpdates' \
                < "$GENESIS_DIR/conway-genesis.json" \
                | sponge "$GENESIS_DIR/conway-genesis.json"
            fi

            # Obtain a base node config and topology
            cp "$TEMPLATE_DIR/config.json" "$GENESIS_DIR/node-config.json"
            cp "$TEMPLATE_DIR/topology-empty-p2p.json" "$GENESIS_DIR/topology.json"
            chmod +w "$GENESIS_DIR/node-config.json" "$GENESIS_DIR/topology.json"

            # Set the node config for entering at Conway era
            jq --sort-keys \
              --argjson jsonUpdates '{
                "LastKnownBlockVersion-Major": 9,
                "LastKnownBlockVersion-Minor": 0,
                "LastKnownBlockVersion-Alt": 0,
                "TestAllegraHardForkAtEpoch": 0,
                "TestAlonzoHardForkAtEpoch": 0,
                "TestBabbageHardForkAtEpoch": 0,
                "TestConwayHardForkAtEpoch": 0,
                "TestMaryHardForkAtEpoch": 0,
                "TestShelleyHardForkAtEpoch": 0}' \
              '. += $jsonUpdates' \
              < "$GENESIS_DIR/node-config.json" \
              | sponge "$GENESIS_DIR/node-config.json"

            # Also prettify the other json files prior to hash calcs
            for i in byron-genesis alonzo-genesis conway-genesis dijkstra-genesis topology; do
              jq --sort-keys < "$GENESIS_DIR/$i.json" | sponge "$GENESIS_DIR/$i.json"
            done

            # Calculate genesis hashes and inject them into the node config file
            HASH_BYRON=$("''${CARDANO_CLI_NO_ERA[@]}" byron genesis print-genesis-hash --genesis-json "$GENESIS_DIR/byron-genesis.json")
            HASH_SHELLEY=$("''${CARDANO_CLI[@]}" genesis hash --genesis "$GENESIS_DIR/shelley-genesis.json")
            HASH_ALONZO=$("''${CARDANO_CLI[@]}" genesis hash --genesis "$GENESIS_DIR/alonzo-genesis.json")
            HASH_CONWAY=$("''${CARDANO_CLI[@]}" genesis hash --genesis "$GENESIS_DIR/conway-genesis.json")
            HASH_DIJKSTRA=$("''${CARDANO_CLI[@]}" genesis hash --genesis "$GENESIS_DIR/dijkstra-genesis.json")
            jq --sort-keys \
              --arg hashByron "$HASH_BYRON" \
              --arg hashShelley "$HASH_SHELLEY" \
              --arg hashAlonzo "$HASH_ALONZO" \
              --arg hashConway "$HASH_CONWAY" \
              --arg hashDijkstra "$HASH_DIJKSTRA" \
              '. += {
                ByronGenesisHash: $hashByron,
                ShelleyGenesisHash: $hashShelley,
                AlonzoGenesisHash: $hashAlonzo,
                ConwayGenesisHash: $hashConway,
                DijkstraGenesisHash: $hashDijkstra
              }' \
              < "$GENESIS_DIR/node-config.json" \
              | sponge "$GENESIS_DIR/node-config.json"

            # Remove unneeded readmes
            fd -e md . "$GENESIS_DIR" -x rm -v

            # Transform the genesis key subdirs into a create-cardano compatible layout
            pushd "$GENESIS_DIR/genesis-keys" &> /dev/null
              for ((i=0; i < "$NUM_GENESIS_KEYS"; i++)); do
                mv "genesis$((i + 1))/key.skey" "shelley.$(printf "%03d" "$i").skey"
                mv "genesis$((i + 1))/key.vkey" "shelley.$(printf "%03d" "$i").vkey"
                rmdir -v "genesis$((i + 1))/"
              done

              mv ../byron-gen-command/genesis-keys.000.key byron.000.key
              chmod 0600 byron.000.key
            popd &> /dev/null

            # Transform the delegate key subdirs into a create-cardano compatible layout
            pushd "$GENESIS_DIR/delegate-keys" &> /dev/null
              for ((i=0; i < "$NUM_GENESIS_KEYS"; i++)); do
                mv "delegate$((i + 1))/kes.skey" "shelley.$(printf "%03d" "$i").kes.skey"
                mv "delegate$((i + 1))/kes.vkey" "shelley.$(printf "%03d" "$i").kes.vkey"
                mv "delegate$((i + 1))/key.skey" "shelley.$(printf "%03d" "$i").skey"
                mv "delegate$((i + 1))/key.vkey" "shelley.$(printf "%03d" "$i").vkey"
                mv "delegate$((i + 1))/opcert.cert" "shelley.$(printf "%03d" "$i").opcert.json"
                mv "delegate$((i + 1))/opcert.counter" "shelley.$(printf "%03d" "$i").counter.json"
                mv "delegate$((i + 1))/vrf.skey" "shelley.$(printf "%03d" "$i").vrf.skey"
                mv "delegate$((i + 1))/vrf.vkey" "shelley.$(printf "%03d" "$i").vrf.vkey"
                rmdir -v "delegate$((i + 1))/"
              done
            popd &> /dev/null

            pushd "$GENESIS_DIR/cc-keys" &> /dev/null
              for ((i=0; i < "$NUM_CC_KEYS"; i++)); do
                mv "cc$((i + 1))/cc.cold.skey" "cc-$((i + 1))-cold.skey"
                mv "cc$((i + 1))/cc.cold.vkey" "cc-$((i + 1))-cold.vkey"
                mv "cc$((i + 1))/cc.hot.skey" "cc-$((i + 1))-hot.skey"
                mv "cc$((i + 1))/cc.hot.vkey" "cc-$((i + 1))-hot.vkey"
                rmdir "cc$((i + 1))/"
              done
            popd &> /dev/null

            # Transform the rich key into a create-cardano compatible layout
            mv "$GENESIS_DIR/utxo-keys/utxo1/utxo.skey" "$GENESIS_DIR/utxo-keys/rich-utxo.skey"
            mv "$GENESIS_DIR/utxo-keys/utxo1/utxo.vkey" "$GENESIS_DIR/utxo-keys/rich-utxo.vkey"
            rmdir -v "$GENESIS_DIR/utxo-keys/utxo1"

            # Determine and save the rich key address
            "''${CARDANO_CLI[@]}" address build \
              --payment-verification-key-file "$GENESIS_DIR/utxo-keys/rich-utxo.vkey" \
              --testnet-magic "$TESTNET_MAGIC" \
              > "$GENESIS_DIR/utxo-keys/rich-utxo.addr"
              chmod 0600 "$GENESIS_DIR/utxo-keys/rich-utxo.addr"

            # Generate a bft bulk credentials file
            pushd "$GENESIS_DIR/delegate-keys" &> /dev/null
              (for ((i=0; i < "$NUM_GENESIS_KEYS"; i++)); do
                cat shelley.00"$i".{opcert.json,vrf.skey,kes.skey} | jq -s
              done) | jq -s > bulk.creds.bft.json
              chmod 0600 bulk.creds.bft.json
            popd &> /dev/null

            # Shape the genesis output directory to match secrets layout expected
            # by cardano-parts for environments and groups. This makes for easier
            # import of new environment secrets.
            pushd "$GENESIS_DIR" &> /dev/null
              mkdir -p envs/"$ENV" rundir
              mv bootstrap-pool envs/"$ENV"/
              mv delegate-keys envs/"$ENV"/
              mv genesis-keys envs/"$ENV"/
              mv cc-keys envs/"$ENV"/
              mv utxo-keys envs/"$ENV"/
              mv node-config.json ./*-genesis.json topology.json rundir/
            popd &> /dev/null

            # Clean up remaining files left by create-testnet-data
            rm -vf "$GENESIS_DIR/byron.genesis.spec.json"
            rmdir -v "$GENESIS_DIR/byron-gen-command"

            fd --type file . "$GENESIS_DIR/envs/$ENV"/ --exec bash -c 'encrypt_check {}'
          '';
        };

        job-create-stake-pool-keys = writeShellApplication {
          name = "job-create-stake-pools";
          runtimeInputs = stdPkgs ++ [cardano-address];
          text = ''
            # Inputs:
            #   [$CURRENT_KES_PERIOD]
            #   [$DEBUG]
            #   [$ERA_CMD]
            #   [$NO_DEPLOY_DIR]
            #   $POOL_NAMES
            #   $STAKE_POOL_DIR
            #   $TESTNET_MAGIC
            #   [$UNSTABLE]
            #   [$USE_BLS]
            #   [$USE_ENCRYPTION]
            #   [$USE_SHELL_BINS]

            [ -n "''${DEBUG:-}" ] && set -x

            ${secretsFns}
            ${selectCardanoCli}

            if [ -z "''${POOL_NAMES:-}" ]; then
              echo "Pool names must be provided as a space delimited string via POOL_NAMES env var"
              exit 1
            elif [ -n "''${POOL_NAMES:-}" ]; then
              read -r -a POOLS <<< "$POOL_NAMES"
            fi

            # BLS keys are a Leios (dijkstra era) feature and opt-in via USE_BLS,
            # so pre-Leios networks are unaffected. Fail early on a mismatch
            # rather than midway through per-pool key generation.
            if [ "''${USE_BLS:-false}" = "true" ] && [ "''${ERA_CMD:-}" != "dijkstra" ]; then
              echo "USE_BLS=true requires ERA_CMD=dijkstra (node key-gen-BLS is a dijkstra-era command)"
              exit 1
            fi

            NO_DEPLOY_DIR="''${NO_DEPLOY_DIR:-$STAKE_POOL_DIR/no-deploy}"
            mkdir -p "$STAKE_POOL_DIR"/deploy "$NO_DEPLOY_DIR"

            # Generate wallet in control of all the funds delegated to the stake pools
            cardano-address recovery-phrase generate > "$STAKE_POOL_DIR"/owner.mnemonic

            # Extract reward address vkey
            cardano-address key from-recovery-phrase Shelley < "$STAKE_POOL_DIR"/owner.mnemonic \
              | cardano-address key child 1852H/1815H/"0"H/2/0 \
              | "''${CARDANO_CLI_NO_ERA[@]}" latest key convert-cardano-address-key --shelley-stake-key \
                --signing-key-file /dev/stdin --out-file /dev/stdout \
              | tee "$STAKE_POOL_DIR"/reward-stake.skey \
              | "''${CARDANO_CLI_NO_ERA[@]}" latest key verification-key --signing-key-file /dev/stdin \
                --verification-key-file /dev/stdout \
              | "''${CARDANO_CLI_NO_ERA[@]}" latest key non-extended-key \
                --extended-verification-key-file /dev/stdin \
                --verification-key-file "$STAKE_POOL_DIR"/reward-stake.vkey

            for ((i=0; i < ''${#POOLS[@]}; i++)); do
              POOL_NAME="''${POOLS[$i]}"
              DEPLOY_FILE="$STAKE_POOL_DIR/deploy/$POOL_NAME"
              NO_DEPLOY_FILE="$NO_DEPLOY_DIR/$POOL_NAME"

              cp "$STAKE_POOL_DIR"/owner.mnemonic "$NO_DEPLOY_FILE"-owner.mnemonic
              cp "$STAKE_POOL_DIR"/reward-stake.skey "$NO_DEPLOY_FILE"-reward-stake.skey
              cp "$STAKE_POOL_DIR"/reward-stake.vkey "$NO_DEPLOY_FILE"-reward-stake.vkey

              # Extract stake skey/vkey needed for pool registration and delegation
              cardano-address key from-recovery-phrase Shelley < "$NO_DEPLOY_FILE"-owner.mnemonic \
                | cardano-address key child 1852H/1815H/"$((i + 1))"H/2/0 \
                | "''${CARDANO_CLI_NO_ERA[@]}" latest key convert-cardano-address-key --shelley-stake-key \
                  --signing-key-file /dev/stdin \
                  --out-file /dev/stdout \
                | tee "$NO_DEPLOY_FILE"-owner-stake.skey \
                | "''${CARDANO_CLI_NO_ERA[@]}" latest key verification-key \
                  --signing-key-file /dev/stdin \
                  --verification-key-file /dev/stdout \
                | "''${CARDANO_CLI_NO_ERA[@]}" latest key non-extended-key \
                  --extended-verification-key-file /dev/stdin \
                  --verification-key-file "$NO_DEPLOY_FILE"-owner-stake.vkey

              # Generate stake addresses for owner and reward
              "''${CARDANO_CLI_NO_ERA[@]}" latest stake-address build \
                --stake-verification-key-file "$NO_DEPLOY_FILE"-owner-stake.vkey \
                --testnet-magic "$TESTNET_MAGIC" \
                --out-file "$NO_DEPLOY_FILE"-owner-stake.addr

              "''${CARDANO_CLI_NO_ERA[@]}" latest stake-address build \
                --stake-verification-key-file "$NO_DEPLOY_FILE"-reward-stake.vkey \
                --testnet-magic "$TESTNET_MAGIC" \
                --out-file "$NO_DEPLOY_FILE"-reward-stake.addr

              # Generate cold, vrf and kes keys
              "''${CARDANO_CLI_NO_ERA[@]}" latest node key-gen \
                --cold-signing-key-file "$NO_DEPLOY_FILE"-cold.skey \
                --verification-key-file "$NO_DEPLOY_FILE"-cold.vkey \
                --operational-certificate-issue-counter-file "$NO_DEPLOY_FILE"-cold.counter

              # Block producers require a copy of the cold.vkey for convienence shell aliases.
              cp "$NO_DEPLOY_FILE"-cold.vkey "$DEPLOY_FILE"-cold.vkey

              "''${CARDANO_CLI_NO_ERA[@]}" latest node key-gen-VRF \
                --signing-key-file "$DEPLOY_FILE"-vrf.skey \
                --verification-key-file "$DEPLOY_FILE"-vrf.vkey

              "''${CARDANO_CLI_NO_ERA[@]}" latest node key-gen-KES \
                --signing-key-file "$DEPLOY_FILE"-kes.skey \
                --verification-key-file "$DEPLOY_FILE"-kes.vkey

              # Optionally generate a BLS key pair (Leios). Deploy key like
              # vrf/kes: the block producer signs Leios votes with the BLS
              # secret at runtime, and it is also consumed at pool registration
              # (--bls-signing-key-file). CARDANO_CLI_LATEST resolves to the
              # dijkstra era command here.
              if [ "''${USE_BLS:-false}" = "true" ]; then
                "''${CARDANO_CLI_LATEST[@]}" node key-gen-BLS \
                  --signing-key-file "$DEPLOY_FILE"-bls.skey \
                  --verification-key-file "$DEPLOY_FILE"-bls.vkey
              fi

              # Generate stake id
              "''${CARDANO_CLI_NO_ERA[@]}" latest stake-pool id \
                --cold-verification-key-file "$NO_DEPLOY_FILE"-cold.vkey \
                --out-file "$NO_DEPLOY_FILE"-pool.id

              # Generate opcert
              "''${CARDANO_CLI_NO_ERA[@]}" latest node issue-op-cert \
                --kes-period "''${CURRENT_KES_PERIOD:-0}" \
                --kes-verification-key-file "$DEPLOY_FILE"-kes.vkey \
                --operational-certificate-issue-counter-file "$NO_DEPLOY_FILE"-cold.counter \
                --cold-signing-key-file "$NO_DEPLOY_FILE"-cold.skey \
                --out-file "$DEPLOY_FILE".opcert

              # Generate bulk creds file for single pool use
              cat "$DEPLOY_FILE"{.opcert,-vrf.skey,-kes.skey} \
                | jq -s \
                | jq -s \
                > "$DEPLOY_FILE"-bulk.creds
            done

            # Generate bulk creds for all pools in the pool names
            (for ((i=0; i < ''${#POOLS[@]}; i++)); do
              cat "$STAKE_POOL_DIR/deploy/''${POOLS[$i]}"{.opcert,-vrf.skey,-kes.skey} | jq -s
            done) | jq -s > "$NO_DEPLOY_DIR/bulk.creds.pools.json"

            # Adjust secrets permissions and clean up
            chmod 0700 "$STAKE_POOL_DIR" "$STAKE_POOL_DIR"/deploy "$NO_DEPLOY_DIR"/
            fd --type file . "$STAKE_POOL_DIR"/deploy "$NO_DEPLOY_DIR"/ --exec chmod 0600
            rm "$STAKE_POOL_DIR"/{owner.mnemonic,reward-stake.skey,reward-stake.vkey}

            fd --type file . "$STAKE_POOL_DIR"/deploy "$NO_DEPLOY_DIR" --exec bash -c 'encrypt_check {}'
          '';
        };

        job-create-stake-pool-bls-keys = writeShellApplication {
          name = "job-create-stake-pool-bls-keys";
          runtimeInputs = stdPkgs;
          text = ''
            # Add a BLS key pair to already-created pools that lack one (e.g.
            # pools made before BLS support). Only the BLS keys are generated;
            # cold/vrf/kes and every other pool key are left untouched, so pool
            # identity and deployed credentials are unchanged. Existing BLS keys
            # are never overwritten. Pair with job-reregister-stake-pools to put
            # the BLS key on chain.
            #
            # Inputs:
            #   [$BLS_SLOT]
            #   [$DEBUG]
            #   [$ERA_CMD]
            #   $POOL_NAMES
            #   $STAKE_POOL_DIR
            #   [$UNSTABLE]
            #   [$USE_ENCRYPTION]
            #   [$USE_SHELL_BINS]

            [ -n "''${DEBUG:-}" ] && set -x

            ${secretsFns}
            ${selectCardanoCli}

            if [ -z "''${POOL_NAMES:-}" ]; then
              echo "Pool names must be provided as a space delimited string via POOL_NAMES env var"
              exit 1
            fi
            read -r -a POOLS <<< "$POOL_NAMES"

            # node key-gen-BLS is a dijkstra-era command.
            if [ "''${ERA_CMD:-}" != "dijkstra" ]; then
              echo "This job requires ERA_CMD=dijkstra (node key-gen-BLS is a dijkstra-era command)"
              exit 1
            fi

            # BLS_SLOT selects which key this job generates:
            #   unset/"" for the active key (...-bls.skey)
            #   "next" for the rotation key (...-bls-next.skey)
            # Only "" and "next" are valid.
            case "''${BLS_SLOT:-}" in
              "" | next) ;;
              *) echo "BLS_SLOT must be unset (active) or 'next', got: ''${BLS_SLOT:-}"; exit 1 ;;
            esac
            BLS_SUFFIX="''${BLS_SLOT:+-$BLS_SLOT}"

            export STAKE_POOL_DIR=''${STAKE_POOL_DIR:-stake-pools}
            mkdir -p "$STAKE_POOL_DIR"/deploy

            for POOL_NAME in "''${POOLS[@]}"; do
              DEPLOY_FILE="$STAKE_POOL_DIR/deploy/$POOL_NAME"
              BLS_BASE="$DEPLOY_FILE-bls$BLS_SUFFIX"

              # Never clobber an existing (possibly already-registered) BLS key,
              # but still run encrypt_check so a key a prior run left plaintext
              # gets encrypted now (encrypt_check no-ops if already encrypted).
              if [ -e "$BLS_BASE".skey ]; then
                echo "job-create-stake-pool-bls-keys: $BLS_BASE.skey exists, skipping key-gen for $POOL_NAME"
                encrypt_check "$BLS_BASE".skey
                [ -e "$BLS_BASE".vkey ] && encrypt_check "$BLS_BASE".vkey
                continue
              fi

              "''${CARDANO_CLI_LATEST[@]}" node key-gen-BLS \
                --signing-key-file "$BLS_BASE".skey \
                --verification-key-file "$BLS_BASE".vkey

              chmod 0600 "$BLS_BASE".skey "$BLS_BASE".vkey
              encrypt_check "$BLS_BASE".skey
              encrypt_check "$BLS_BASE".vkey
              echo "job-create-stake-pool-bls-keys: created BLS ''${BLS_SLOT:-active} key for $POOL_NAME"
            done
          '';
        };

        job-rotate-stake-pool-bls-keys = writeShellApplication {
          name = "job-rotate-stake-pool-bls-keys";
          runtimeInputs = stdPkgs;
          text = ''
            # Promote each pool's rotation BLS key into the active slot: the
            # "-next" key becomes the active "-bls" key and the old active key is
            # replaced. Run this AFTER the new key has activated on chain; the
            # node already switched to it on its own, so there is no deadline and
            # a late promote only means carrying a harmless extra deployed key.
            #
            # Rotation flow:
            #   BLS_SLOT=next job-create-stake-pool-bls-keys
            #   BLS_SLOT=next job-reregister-stake-pools
            #   job-stage-stake-pool-bls-rotation
            #   deploy,
            #   after next BLS activation, run job to return the pool to single BLS key state.
            #
            # Inputs:
            #   [$DEBUG]
            #   $POOL_NAMES
            #   $STAKE_POOL_DIR
            #   [$UNSTABLE]
            #   [$USE_ENCRYPTION]
            #   [$USE_SHELL_BINS]

            [ -n "''${DEBUG:-}" ] && set -x

            ${secretsFns}

            if [ -z "''${POOL_NAMES:-}" ]; then
              echo "Pool names must be provided as a space delimited string via POOL_NAMES env var"
              exit 1
            fi
            read -r -a POOLS <<< "$POOL_NAMES"

            export STAKE_POOL_DIR=''${STAKE_POOL_DIR:-stake-pools}
            mkdir -p "$STAKE_POOL_DIR"/deploy

            for POOL_NAME in "''${POOLS[@]}"; do
              DEPLOY_FILE="$STAKE_POOL_DIR/deploy/$POOL_NAME"

              if [ ! -e "$DEPLOY_FILE"-bls-next.skey ]; then
                echo "job-rotate-stake-pool-bls-keys: no $DEPLOY_FILE-bls-next.skey, nothing to promote for $POOL_NAME"
                continue
              fi

              # Keys are stored encrypted in place, so moving the stored file just
              # renames the ciphertext; encrypt_check afterwards covers a -next key
              # that a prior run happened to leave plaintext.
              mv -f "$DEPLOY_FILE"-bls-next.skey "$DEPLOY_FILE"-bls.skey
              [ -e "$DEPLOY_FILE"-bls-next.vkey ] && mv -f "$DEPLOY_FILE"-bls-next.vkey "$DEPLOY_FILE"-bls.vkey

              encrypt_check "$DEPLOY_FILE"-bls.skey
              [ -e "$DEPLOY_FILE"-bls.vkey ] && encrypt_check "$DEPLOY_FILE"-bls.vkey
              echo "job-rotate-stake-pool-bls-keys: promoted -next BLS key to active for $POOL_NAME"
            done
          '';
        };

        job-stage-stake-pool-bls-rotation = writeShellApplication {
          name = "job-stage-stake-pool-bls-rotation";
          runtimeInputs = stdPkgs;
          text = ''
            # Rewrite each pool's deployed BLS key file as a JSON array holding
            # the active key and then the "-next" key, so a deploy during a
            # rotation carries both.
            #
            # --shelley-bls-key is not repeatable and takes one file, either a
            # single text envelope or a JSON array of them, and the node votes
            # with every key in it that holds a committee seat. Deploying the
            # active key alone would take the pool dark on the seat its new key
            # holds from the activation boundary, so both travel in the one file.
            #
            # Run after the "-next" key is registered on chain and before the
            # deploy; job-rotate-stake-pool-bls-keys collapses the file back to
            # a single key afterwards. Nothing is lost here: the active key is
            # the array's first element and that job overwrites the file with
            # the "-next" key outright.
            #
            # Idempotent, so a re-run after a partial failure finishes the rest:
            # a pool whose deployed file already carries the next key is left
            # alone. An already-array file is appended to rather than wrapped,
            # which also covers a deployed bundle of several pools' keys.
            #
            # Inputs:
            #   [$DEBUG]
            #   $POOL_NAMES
            #   $STAKE_POOL_DIR
            #   [$UNSTABLE]
            #   [$USE_DECRYPTION]
            #   [$USE_ENCRYPTION]
            #   [$USE_SHELL_BINS]

            [ -n "''${DEBUG:-}" ] && set -x

            ${secretsFns}

            if [ -z "''${POOL_NAMES:-}" ]; then
              echo "Pool names must be provided as a space delimited string via POOL_NAMES env var"
              exit 1
            fi
            read -r -a POOLS <<< "$POOL_NAMES"

            export STAKE_POOL_DIR=''${STAKE_POOL_DIR:-stake-pools}

            for POOL_NAME in "''${POOLS[@]}"; do
              DEPLOY_FILE="$STAKE_POOL_DIR/deploy/$POOL_NAME"
              ACTIVE="$DEPLOY_FILE-bls.skey"
              NEXT="$DEPLOY_FILE-bls-next.skey"

              if [ ! -e "$NEXT" ]; then
                echo "job-stage-stake-pool-bls-rotation: no $NEXT, nothing to stage for $POOL_NAME"
                continue
              fi

              if [ ! -e "$ACTIVE" ]; then
                echo "job-stage-stake-pool-bls-rotation: no $ACTIVE for $POOL_NAME, skipping" >&2
                continue
              fi

              ACTIVE_JSON=$(eval cat "$(decrypt_check "$ACTIVE")")
              NEXT_JSON=$(eval cat "$(decrypt_check "$NEXT")")

              if jq -e --argjson n "$NEXT_JSON" \
                  'type == "array" and any(.[]; .cborHex == $n.cborHex)' \
                  <<< "$ACTIVE_JSON" &> /dev/null; then
                echo "job-stage-stake-pool-bls-rotation: $POOL_NAME already carries its next key, skipping"
                continue
              fi

              # Active first so the file reads as current then incoming. Order
              # does not affect voting, every key is tried against every seat.
              jq -n --argjson a "$ACTIVE_JSON" --argjson n "$NEXT_JSON" \
                'if ($a | type) == "array" then $a + [$n] else [$a, $n] end' \
                > "$ACTIVE".tmp
              mv -f "$ACTIVE".tmp "$ACTIVE"
              encrypt_check "$ACTIVE"
              echo "job-stage-stake-pool-bls-rotation: staged rotation pair for $POOL_NAME"
            done
          '';
        };

        job-delegate-rewards-stake-key = writeShellApplication {
          name = "job-delegate-rewards-stake-key";
          runtimeInputs = stdPkgs;
          text = ''
            # Inputs:
            #   [$DEBUG]
            #   [$ERA] (deprecated `--$ERA-era` flag)
            #   [$ERA_CMD]
            #   [$FEE]
            #   [$NO_DEPLOY_DIR]
            #   $PAYMENT_KEY
            #   [$POOL_DELEG_INDEX]
            #   $POOL_NAMES
            #   [$STAKE_POOL_DIR]
            #   [$SUBMIT_TX]
            #   [$UNSTABLE]
            #   [$USE_DECRYPTION]
            #   [$USE_ENCRYPTION]
            #   [$USE_SHELL_BINS]
            #   [$UTXO]

            [ -n "''${DEBUG:-}" ] && set -x

            export STAKE_POOL_DIR=''${STAKE_POOL_DIR:-stake-pools}

            ${secretsFns}
            ${selectCardanoCli}

            if [ -z "''${FEE:-}" ]; then
              echo "Fee for rewards delegation tx is defaulting to 200000 lovelace"
              FEE="200000"
            fi

            if [ -z "''${POOL_NAMES:-}" ]; then
              echo "Pool names must be provided as a space delimited string via POOL_NAMES env var"
              exit 1
            elif [ -n "''${POOL_NAMES:-}" ]; then
              read -r -a POOLS <<< "$POOL_NAMES"
            fi

            POOL_DELEG_INDEX=''${POOL_DELEG_INDEX:-"0"}
            NUM_POOLS=$((''${#POOLS[@]}))
            if ! { [ "$POOL_DELEG_INDEX" -ge "0" ] && [ "$POOL_DELEG_INDEX" -lt "$NUM_POOLS" ]; }; then
              echo "The pool delegation must be the element index of the pool list and defaults to 0"
              exit 1
            fi

            NO_DEPLOY_DIR="''${NO_DEPLOY_DIR:-$STAKE_POOL_DIR/no-deploy}"
            mkdir -p "$STAKE_POOL_DIR"/deploy "$NO_DEPLOY_DIR"

            CHANGE_ADDRESS=$(
              "''${CARDANO_CLI_NO_ERA[@]}" latest address build \
                --payment-verification-key-file "$(decrypt_check "$PAYMENT_KEY".vkey)" \
                --testnet-magic "$TESTNET_MAGIC"
            )

            POOL_NAME="''${POOLS[$POOL_DELEG_INDEX]}"
            NO_DEPLOY_FILE="$NO_DEPLOY_DIR/$POOL_NAME"

            # Generate stake delegation certificate
            if [ -z "''${ERA_CMD:-}" ] || [ "''${ERA_CMD:-}" = "legacy" ]; then
              unset ERA_MOD
            else
              ERA_MOD="stake-"
            fi

            "''${CARDANO_CLI_COMPAT[@]}" stake-address ''${ERA_MOD:+$ERA_MOD}delegation-certificate \
              --cold-verification-key-file "$(decrypt_check "$NO_DEPLOY_FILE"-cold.vkey)" \
              --stake-verification-key-file "$(decrypt_check "$NO_DEPLOY_FILE"-reward-stake.vkey)" \
              --out-file "$POOL_NAME"-reward-delegation.cert

            # Generate transaction
            if [ -z "''${UTXO:-}" ]; then
              UTXO=$(
                "''${CARDANO_CLI_NO_ERA[@]}" latest query utxo \
                  --address "$CHANGE_ADDRESS" \
                  --testnet-magic "$TESTNET_MAGIC" \
                | jq -r --arg fee "$FEE" 'to_entries
                  |
                    [
                      sort_by(.value.value.lovelace)[]
                        | select(.value.value.lovelace > ($fee | tonumber))
                        | {"txin": .key, "address": .value.address, "amount": .value.value.lovelace}
                    ]
                  [0]'
              )
            fi

            TXIN=$(jq -r '.txin' <<< "$UTXO")
            TXVAL=$(jq -r '.amount' <<< "$UTXO")
            CHANGE=$((TXVAL - FEE))

            # Generate arrays needed for build/sign commands
            BUILD_TX_ARGS=()
            SIGN_TX_ARGS=()

            # Generate arrays needed for build/sign commands
            BUILD_TX_ARGS+=("--certificate-file" "$POOL_NAME-reward-delegation.cert")
            SIGN_TX_ARGS+=("--signing-key-file" "$(decrypt_check "$NO_DEPLOY_FILE-reward-stake.skey")")
            SIGN_TX_ARGS+=("--signing-key-file" "$(decrypt_check "$NO_DEPLOY_FILE-cold.skey")")

            if [ "''${ERA_CMD:-alonzo}" != "conway" ] && [ "''${ERA_CMD:-alonzo}" != "dijkstra" ]; then
              "''${CARDANO_CLI_COMPAT[@]}" transaction signed-transaction \
                --tx-in "$TXIN" \
                --tx-out "$CHANGE_ADDRESS+$CHANGE" \
                --fee "$FEE" \
                --signing-key-file "$(decrypt_check "$PAYMENT_KEY".skey)" \
                "''${BUILD_TX_ARGS[@]}" \
                "''${SIGN_TX_ARGS[@]}" \
                --out-file "$POOL_NAME"-tx-pool-deleg.txsigned
            else
              "''${CARDANO_CLI[@]}" transaction build-raw \
                --tx-in "$TXIN" \
                --tx-out "$CHANGE_ADDRESS+$CHANGE" \
                --fee "$FEE" \
                "''${BUILD_TX_ARGS[@]}" \
                --out-file "$POOL_NAME"-tx-pool-deleg.txbody

              "''${CARDANO_CLI[@]}" transaction sign \
                --tx-body-file "$POOL_NAME"-tx-pool-deleg.txbody \
                --out-file "$POOL_NAME"-tx-pool-deleg.txsigned \
                --signing-key-file "$(decrypt_check "$PAYMENT_KEY".skey)" \
                "''${SIGN_TX_ARGS[@]}"
            fi

            if [ "''${SUBMIT_TX:-true}" = "true" ]; then
              "''${CARDANO_CLI_NO_ERA[@]}" latest transaction submit --testnet-magic "$TESTNET_MAGIC" --tx-file "$POOL_NAME"-tx-pool-deleg.txsigned
            fi
          '';
        };

        job-register-stake-pools = writeShellApplication {
          name = "job-register-stake-pools";
          runtimeInputs = stdPkgs ++ [pkgs.curl];
          text = ''
            # Inputs:
            #   [$DEBUG]
            #   [$ERA] (deprecated `--$ERA-era` flag)
            #   [$ERA_CMD]
            #   [$FEE]
            #   [$NO_DEPLOY_DIR]
            #   $PAYMENT_KEY
            #   [$POOL_COST]
            #   [$POOL_MARGIN]
            #   [$POOL_METADATA_BASE_URL]
            #   [$POOL_METADATA_URL]
            #   $POOL_NAMES
            #   [$POOL_PLEDGE]
            #   [$POOL_RELAY]
            #   [$POOL_RELAY_PORT]
            #   [$STAKE_ADDRESS_DEPOSIT]
            #   [$STAKE_POOL_DEPOSIT]
            #   [$BLS_SLOT]
            #   [$STAKE_POOL_DIR]
            #   [$SUBMIT_TX]
            #   [$UNSTABLE]
            #   [$USE_BLS]
            #   [$USE_DECRYPTION]
            #   [$USE_ENCRYPTION]
            #   [$USE_SHELL_BINS]
            #   [$UTXO]

            [ -n "''${DEBUG:-}" ] && set -x

            export STAKE_POOL_DIR=''${STAKE_POOL_DIR:-stake-pools}

            ${secretsFns}
            ${selectCardanoCli}
            ${blsFns}

            if [ -z "''${FEE:-}" ]; then
              echo "Fee for stake pool registration tx is defaulting to 300000 lovelace"
              FEE="300000"
            fi

            if [ -z "''${POOL_MARGIN:-}" ]; then
              echo "Pool margin is defaulting to 1"
              POOL_MARGIN="1"
            fi

            if [ -z "''${POOL_NAMES:-}" ]; then
              echo "Pool names must be provided as a space delimited string via POOL_NAMES env var"
              exit 1
            elif [ -n "''${POOL_NAMES:-}" ]; then
              read -r -a POOLS <<< "$POOL_NAMES"
            fi

            # BLS pool registration (--bls-signing-key-file) is a dijkstra-era
            # feature; opt-in via USE_BLS. Fail early rather than mid-loop.
            if [ "''${USE_BLS:-false}" = "true" ] && [ "''${ERA_CMD:-}" != "dijkstra" ]; then
              echo "USE_BLS=true requires ERA_CMD=dijkstra for BLS pool registration"
              exit 1
            fi

            if [ -z "''${POOL_PLEDGE:-}" ]; then
              echo "Pool pledge is defaulting to 10 million ADA"
              POOL_PLEDGE="10000000000000"
            fi

            if [ -z "''${POOL_COST:-}" ]; then
              echo "Pool cost is defaulting to 500000000 lovelace"
              POOL_COST="500000000"
            fi

            if [ -z "''${STAKE_ADDRESS_DEPOSIT:-}" ]; then
              echo "Stakepool deposit is defaulting to 2000000 lovelace"
              STAKE_ADDRESS_DEPOSIT="2000000"
            fi

            if [ -z "''${STAKE_POOL_DEPOSIT:-}" ]; then
              echo "Stakepool deposit is defaulting to 500000000 lovelace"
              STAKE_POOL_DEPOSIT="500000000"
            fi

            NO_DEPLOY_DIR="''${NO_DEPLOY_DIR:-$STAKE_POOL_DIR/no-deploy}"
            mkdir -p "$STAKE_POOL_DIR"/deploy "$NO_DEPLOY_DIR"

            NUM_POOLS=$((''${#POOLS[@]}))
            CHANGE_ADDRESS=$(
              "''${CARDANO_CLI_NO_ERA[@]}" latest address build \
                --payment-verification-key-file "$(decrypt_check "$PAYMENT_KEY".vkey)" \
                --testnet-magic "$TESTNET_MAGIC"
            )

            for ((i=0; i < NUM_POOLS; i++)); do
              POOL_NAME="''${POOLS[$i]}"
              DEPLOY_FILE="$STAKE_POOL_DIR/deploy/$POOL_NAME"
              NO_DEPLOY_FILE="$NO_DEPLOY_DIR/$POOL_NAME"

              METADATA_ARGS=()
              POOL_ARGS=()

              if [ -n "''${POOL_METADATA_BASE_URL:-}" ]; then
                # Pool metadata is one file per group, named <group>.json, where
                # the group is the pool name's first dash-delimited token, e.g.
                # leios1-bp-a-1 -> leios1.json. Pools are registered one
                # group at a time with their own STAKE_POOL_DIR=secrets/groups/
                # <group> (see docs/explain/new-pool.md -- batching would share
                # owner/reward secrets), so this maps the run's pool to its file.
                POOL_METADATA_URL="$POOL_METADATA_BASE_URL/''${POOL_NAME%%-*}.json"
                POOL_METADATA_HASH=$(curl --silent "$POOL_METADATA_URL"|"''${CARDANO_CLI_NO_ERA[@]}" latest stake-pool metadata-hash --pool-metadata-file /dev/stdin)
                METADATA_ARGS+=("--metadata-url" "$POOL_METADATA_URL" "--metadata-hash" "$POOL_METADATA_HASH")
              elif [ -n "''${POOL_METADATA_URL:-}" ]; then
                POOL_METADATA_HASH=$(curl --silent "$POOL_METADATA_URL"|"''${CARDANO_CLI_NO_ERA[@]}" latest stake-pool metadata-hash --pool-metadata-file /dev/stdin)
                METADATA_ARGS+=("--metadata-url" "$POOL_METADATA_URL" "--metadata-hash" "$POOL_METADATA_HASH")
              fi

              if [ -n "''${POOL_RELAY:-}" ]; then
                POOL_ARGS+=(--single-host-pool-relay "$POOL_RELAY")
              fi

              if [ -n "''${POOL_RELAY_PORT:-}" ]; then
                POOL_ARGS+=(--pool-relay-port "$POOL_RELAY_PORT")
              fi

              # Optionally bind this pool's BLS key into its registration cert
              # (Leios/dijkstra). Empty unless USE_BLS=true, so it is a no-op for
              # every other network. The dijkstra registration-certificate below
              # is the only cert command that receives it.
              #
              # BLS_SLOT selects which key goes on chain:
              #   unset/"" for the active key (...-bls.skey)
              #   "next" for the rotation key (...-bls-next.skey)
              BLS_ARGS=()
              if [ "''${USE_BLS:-false}" = "true" ]; then
                case "''${BLS_SLOT:-}" in
                  "" | next) ;;
                  *) echo "BLS_SLOT must be unset (active) or 'next', got: ''${BLS_SLOT:-}"; exit 1 ;;
                esac
                BLS_SUFFIX="''${BLS_SLOT:+-$BLS_SLOT}"
                bls_envelope_normalize "$DEPLOY_FILE-bls$BLS_SUFFIX.skey"
                bls_envelope_normalize "$DEPLOY_FILE-bls$BLS_SUFFIX.vkey"
                BLS_ARGS+=(--bls-signing-key-file "$(bls_key_arg "$DEPLOY_FILE-bls$BLS_SUFFIX.skey")")
              fi

              # Generate stake registration and delegation certificate
              if [ "$ERA_CMD" = "conway" ] || [ "$ERA_CMD" = "dijkstra" ]; then
                eraArgs=("--key-reg-deposit-amt" "$STAKE_ADDRESS_DEPOSIT")
              else
                eraArgs=()
              fi

              "''${CARDANO_CLI_COMPAT[@]}" stake-address registration-certificate \
                --stake-verification-key-file "$(decrypt_check "$NO_DEPLOY_FILE"-owner-stake.vkey)" \
                --out-file "$POOL_NAME"-owner-registration.cert \
                "''${eraArgs[@]}"

              # Include the shared wallet pool rewards registration certificate only once
              if [ "$i" = "0" ]; then
                "''${CARDANO_CLI_COMPAT[@]}" stake-address registration-certificate \
                  --stake-verification-key-file "$(decrypt_check "$NO_DEPLOY_FILE"-reward-stake.vkey)" \
                  --out-file "$POOL_NAME"-reward-registration.cert \
                  "''${eraArgs[@]}"
              fi

              # Generate stake delegation certificate
              if [ -z "''${ERA_CMD:-}" ] || [ "''${ERA_CMD:-}" = "legacy" ]; then
                unset ERA_MOD
              else
                ERA_MOD="stake-"
              fi

              if [ "''${ERA_CMD:-alonzo}" != "conway" ] && [ "''${ERA_CMD:-alonzo}" != "dijkstra" ]; then
                "''${CARDANO_CLI_COMPAT[@]}" stake-address ''${ERA_MOD:+$ERA_MOD}delegation-certificate \
                  --cold-verification-key-file "$(decrypt_check "$NO_DEPLOY_FILE"-cold.vkey)" \
                  --stake-verification-key-file "$(decrypt_check "$NO_DEPLOY_FILE"-owner-stake.vkey)" \
                  --out-file "$POOL_NAME"-owner-delegation.cert

                "''${CARDANO_CLI_COMPAT[@]}" stake-pool registration-certificate \
                  --testnet-magic "$TESTNET_MAGIC" \
                  --cold-verification-key-file "$(decrypt_check "$NO_DEPLOY_FILE"-cold.vkey)" \
                  --pool-cost "$POOL_COST" \
                  --pool-margin "$POOL_MARGIN" \
                  --pool-owner-stake-verification-key-file "$(decrypt_check "$NO_DEPLOY_FILE"-owner-stake.vkey)" \
                  --pool-pledge "$POOL_PLEDGE" \
                  "''${POOL_ARGS[@]}" \
                  --pool-reward-account-verification-key-file "$(decrypt_check "$NO_DEPLOY_FILE"-reward-stake.vkey)" \
                  --vrf-verification-key-file "$(decrypt_check "$DEPLOY_FILE"-vrf.vkey)" \
                  "''${METADATA_ARGS[@]}" \
                  --out-file "$POOL_NAME"-registration.cert
              else
                "''${CARDANO_CLI[@]}" stake-address ''${ERA_MOD:+$ERA_MOD}delegation-certificate \
                  --cold-verification-key-file "$(decrypt_check "$NO_DEPLOY_FILE"-cold.vkey)" \
                  --stake-verification-key-file "$(decrypt_check "$NO_DEPLOY_FILE"-owner-stake.vkey)" \
                  --out-file "$POOL_NAME"-owner-delegation.cert

                "''${CARDANO_CLI[@]}" stake-pool registration-certificate \
                  --testnet-magic "$TESTNET_MAGIC" \
                  --cold-verification-key-file "$(decrypt_check "$NO_DEPLOY_FILE"-cold.vkey)" \
                  --pool-cost "$POOL_COST" \
                  --pool-margin "$POOL_MARGIN" \
                  --pool-owner-stake-verification-key-file "$(decrypt_check "$NO_DEPLOY_FILE"-owner-stake.vkey)" \
                  --pool-pledge "$POOL_PLEDGE" \
                  "''${POOL_ARGS[@]}" \
                  --pool-reward-account-verification-key-file "$(decrypt_check "$NO_DEPLOY_FILE"-reward-stake.vkey)" \
                  --vrf-verification-key-file "$(decrypt_check "$DEPLOY_FILE"-vrf.vkey)" \
                  "''${BLS_ARGS[@]}" \
                  "''${METADATA_ARGS[@]}" \
                  --out-file "$POOL_NAME"-registration.cert
              fi
            done

            # Generate the reward payment address
            "''${CARDANO_CLI_NO_ERA[@]}" latest address build \
              --payment-verification-key-file "$(decrypt_check "$PAYMENT_KEY".vkey)" \
              --stake-verification-key-file "$(decrypt_check "$NO_DEPLOY_FILE"-reward-stake.vkey)" \
              --testnet-magic "$TESTNET_MAGIC" \
              --out-file "$NO_DEPLOY_FILE"-reward-payment-stake.addr
            chmod 0600 "$NO_DEPLOY_FILE"-reward-payment-stake.addr
            encrypt_check "$NO_DEPLOY_FILE"-reward-payment-stake.addr

            # Total lovelace this tx must draw from a single input:
            #   * per pool: the pledge output plus the pool registration deposit
            #   * stake address deposits: one per pool owner plus the shared reward account
            #   * the tx fee
            REQUIRED=$((NUM_POOLS * (POOL_PLEDGE + STAKE_POOL_DEPOSIT) + (NUM_POOLS + 1) * STAKE_ADDRESS_DEPOSIT + FEE))

            # Generate transaction
            if [ -z "''${UTXO:-}" ]; then
              # Pick the smallest single UTxO that still fully covers REQUIRED
              UTXO=$(
                "''${CARDANO_CLI_NO_ERA[@]}" latest query utxo \
                  --address "$CHANGE_ADDRESS" \
                  --testnet-magic "$TESTNET_MAGIC" \
                | jq -r --arg required "$REQUIRED" 'to_entries
                  |
                    [
                      sort_by(.value.value.lovelace)[]
                        | select(.value.value.lovelace > ($required | tonumber))
                        | {"txin": .key, "address": .value.address, "amount": .value.value.lovelace}
                    ]
                  [0]'
              )
            fi

            if [ -z "''${UTXO:-}" ] || [ "$UTXO" = "null" ]; then
              echo "No single UTxO at $CHANGE_ADDRESS covers the required $REQUIRED lovelace for pool registration:"
              echo "  pools=$NUM_POOLS pledge=$POOL_PLEDGE pool_deposit=$STAKE_POOL_DEPOSIT stake_deposit=$STAKE_ADDRESS_DEPOSIT fee=$FEE"
              echo "Fund the payment address with a large enough UTxO, or set the UTXO env var to a specific input."
              exit 1
            fi

            TXIN=$(jq -r '.txin' <<< "$UTXO")
            TXVAL=$(jq -r '.amount' <<< "$UTXO")
            CHANGE=$((TXVAL - REQUIRED))

            # Generate arrays needed for build/sign commands
            BUILD_TX_ARGS=()
            SIGN_TX_ARGS=()

            # Generate arrays needed for build/sign commands
            for ((i=0; i < NUM_POOLS; i++)); do
              POOL_NAME="''${POOLS[$i]}"
              DEPLOY_FILE="$STAKE_POOL_DIR/deploy/$POOL_NAME"
              NO_DEPLOY_FILE="$NO_DEPLOY_DIR/$POOL_NAME"

              STAKE_POOL_ADDR=$(
                "''${CARDANO_CLI_NO_ERA[@]}" latest address build \
                --payment-verification-key-file "$(decrypt_check "$PAYMENT_KEY".vkey)" \
                --stake-verification-key-file "$(decrypt_check "$NO_DEPLOY_FILE"-owner-stake.vkey)" \
                --testnet-magic "$TESTNET_MAGIC" \
                | tee "$NO_DEPLOY_FILE"-owner-payment-stake.addr
              )
              chmod 0600 "$NO_DEPLOY_FILE"-owner-payment-stake.addr
              encrypt_check "$NO_DEPLOY_FILE"-owner-payment-stake.addr

              if [ "$POOL_PLEDGE" -gt 0 ]; then
                BUILD_TX_ARGS+=("--tx-out" "$STAKE_POOL_ADDR+$POOL_PLEDGE")
              fi

              # Include the shared wallet pool rewards registration certificate only once
              if [ "$i" = "0" ]; then
                BUILD_TX_ARGS+=("--certificate-file" "$POOL_NAME-reward-registration.cert")
                SIGN_TX_ARGS+=("--signing-key-file" "$(decrypt_check "$NO_DEPLOY_FILE-reward-stake.skey")")
              fi

              BUILD_TX_ARGS+=("--certificate-file" "$POOL_NAME-owner-registration.cert")
              BUILD_TX_ARGS+=("--certificate-file" "$POOL_NAME-registration.cert")
              BUILD_TX_ARGS+=("--certificate-file" "$POOL_NAME-owner-delegation.cert")
              SIGN_TX_ARGS+=("--signing-key-file" "$(decrypt_check "$NO_DEPLOY_FILE-cold.skey")")
              SIGN_TX_ARGS+=("--signing-key-file" "$(decrypt_check "$NO_DEPLOY_FILE-owner-stake.skey")")
            done

            if [ "''${ERA_CMD:-alonzo}" != "conway" ] && [ "''${ERA_CMD:-alonzo}" != "dijkstra" ]; then
              "''${CARDANO_CLI_COMPAT[@]}" transaction signed-transaction \
                --tx-in "$TXIN" \
                --tx-out "$CHANGE_ADDRESS+$CHANGE" \
                --fee "$FEE" \
                --signing-key-file "$(decrypt_check "$PAYMENT_KEY".skey)" \
                "''${BUILD_TX_ARGS[@]}" \
                "''${SIGN_TX_ARGS[@]}" \
                --out-file "''${POOLS[0]}"-tx-pool-reg.txsigned
            else
              "''${CARDANO_CLI[@]}" transaction build-raw \
                --tx-in "$TXIN" \
                --tx-out "$CHANGE_ADDRESS+$CHANGE" \
                --fee "$FEE" \
                "''${BUILD_TX_ARGS[@]}" \
                --out-file "''${POOLS[0]}"-tx-pool-reg.txbody

              "''${CARDANO_CLI[@]}" transaction sign \
                --tx-body-file "''${POOLS[0]}"-tx-pool-reg.txbody \
                --out-file "''${POOLS[0]}"-tx-pool-reg.txsigned \
                --signing-key-file "$(decrypt_check "$PAYMENT_KEY".skey)" \
                "''${SIGN_TX_ARGS[@]}"
            fi

            if [ "''${SUBMIT_TX:-true}" = "true" ]; then
              "''${CARDANO_CLI_NO_ERA[@]}" latest transaction submit --testnet-magic "$TESTNET_MAGIC" --tx-file "''${POOLS[0]}"-tx-pool-reg.txsigned
            fi
          '';
        };

        job-reregister-stake-pools = writeShellApplication {
          name = "job-reregister-stake-pools";
          runtimeInputs = stdPkgs ++ [pkgs.curl];
          text = ''
            # Re-register already-registered pools, reusing their existing
            # cold/vrf/owner/reward keys, to update on-chain pool parameters --
            # in particular to add a BLS key (USE_BLS=true) to pools created
            # before BLS support (generate the keys first with
            # job-create-stake-pool-bls-keys).
            #
            # A pool registration certificate is ABSOLUTE, not a delta: every
            # parameter below must match the pool's current on-chain registration
            # or it will silently change at the next epoch boundary. The defaults
            # mirror job-register-stake-pools (POOL_COST 500000000, margin, pledge,
            # relays, metadata), so a faithful re-registration passes the same
            # POOL_* inputs the pool was first registered with.
            #
            # Unlike job-register-stake-pools this does NOT register stake
            # addresses, delegate, create pledge outputs, or pay a deposit
            # (re-registration reuses the existing pool deposit): the transaction
            # carries only the pool registration cert(s) and pays the tx fee.
            #
            # BLS_ONLY=true uses the CLI to copy pool parameters from the
            # node, changing only the BLS key. BLS_PARAMS selects current (default)
            # or pending parameters. Explicit POOL_* parameter overrides are
            # ignored with a warning each. The existing local cold/owner keys must
            # still cover the required witnesses.
            #
            # POOL_REGISTRATION_CERT uses an existing plaintext certificate as-is
            # for exactly one pool, bypassing all certificate generation and BLS
            # queries. POOL_NAMES still selects the local cold/owner signing keys.
            # Review the certificate's pool ID, owners and parameters first.
            #
            # Inputs:
            #   [$BLS_ONLY]
            #   [$BLS_PARAMS]
            #   [$DEBUG]
            #   [$ERA_CMD]
            #   [$FEE]
            #   [$NO_DEPLOY_DIR]
            #   $PAYMENT_KEY
            #   [$POOL_COST]
            #   [$POOL_MARGIN]
            #   [$POOL_METADATA_BASE_URL]
            #   [$POOL_METADATA_URL]
            #   $POOL_NAMES
            #   [$POOL_PLEDGE]
            #   [$POOL_REGISTRATION_CERT]
            #   [$POOL_RELAY]
            #   [$POOL_RELAY_PORT]
            #   [$STAKE_POOL_DIR]
            #   [$SUBMIT_TX]
            #   [$BLS_SLOT]
            #   $TESTNET_MAGIC
            #   [$UNSTABLE]
            #   [$USE_BLS]
            #   [$USE_DECRYPTION]
            #   [$USE_ENCRYPTION]
            #   [$USE_SHELL_BINS]
            #   [$UTXO]

            [ -n "''${DEBUG:-}" ] && set -x

            export STAKE_POOL_DIR=''${STAKE_POOL_DIR:-stake-pools}

            ${secretsFns}
            ${selectCardanoCli}
            ${blsFns}

            if [ -z "''${FEE:-}" ]; then
              echo "Fee for stake pool re-registration tx is defaulting to 300000 lovelace"
              FEE="300000"
            fi

            if [ -z "''${POOL_NAMES:-}" ]; then
              echo "Pool names must be provided as a space delimited string via POOL_NAMES env var"
              exit 1
            fi
            read -r -a POOLS <<< "$POOL_NAMES"

            if [ -n "''${POOL_REGISTRATION_CERT:-}" ]; then
              if [ "''${#POOLS[@]}" -ne 1 ]; then
                echo "POOL_REGISTRATION_CERT requires exactly one pool in POOL_NAMES" >&2
                exit 1
              fi
              if [ ! -f "$POOL_REGISTRATION_CERT" ] || [ ! -r "$POOL_REGISTRATION_CERT" ] || [ ! -s "$POOL_REGISTRATION_CERT" ]; then
                echo "POOL_REGISTRATION_CERT must be a readable, nonempty certificate file: $POOL_REGISTRATION_CERT" >&2
                exit 1
              fi
              for PARAM in USE_BLS BLS_ONLY BLS_PARAMS BLS_SLOT POOL_COST POOL_MARGIN POOL_PLEDGE POOL_RELAY POOL_RELAY_PORT POOL_METADATA_URL POOL_METADATA_BASE_URL; do
                if [ -n "''${!PARAM:-}" ]; then
                  echo "WARNING: POOL_REGISTRATION_CERT uses the supplied certificate unchanged; ignoring $PARAM" >&2
                fi
              done
              echo "Using existing pool registration certificate: $POOL_REGISTRATION_CERT"
            else
              # BLS pool registration (--bls-signing-key-file) is a dijkstra-era
              # feature; opt-in via USE_BLS. Fail early rather than mid-loop.
              if [ "''${USE_BLS:-false}" = "true" ] && [ "''${ERA_CMD:-}" != "dijkstra" ]; then
                echo "USE_BLS=true requires ERA_CMD=dijkstra for BLS pool registration"
                exit 1
              fi

              case "''${BLS_ONLY:-false}" in
                true | false) ;;
                *) echo "BLS_ONLY must be true or false"; exit 1 ;;
              esac
              if [ "''${BLS_ONLY:-false}" = "true" ]; then
                if [ "''${USE_BLS:-false}" != "true" ] || [ "''${ERA_CMD:-}" != "dijkstra" ]; then
                  echo "BLS_ONLY=true requires USE_BLS=true and ERA_CMD=dijkstra"
                  exit 1
                fi
                case "''${BLS_PARAMS:-current}" in
                  current | pending) ;;
                  *) echo "BLS_PARAMS must be current or pending"; exit 1 ;;
                esac
                for PARAM in POOL_COST POOL_MARGIN POOL_PLEDGE POOL_RELAY POOL_RELAY_PORT POOL_METADATA_URL POOL_METADATA_BASE_URL; do
                  if [ -n "''${!PARAM:-}" ]; then
                    echo "WARNING: BLS_ONLY=true ignores $PARAM and preserves on-chain parameters; use BLS_ONLY=false to apply overrides" >&2
                  fi
                done
                # Fail before decrypting keys when the selected CLI is too old.
                "''${CARDANO_CLI[@]}" stake-pool bls-registration-certificate online --help > /dev/null
              else
                if [ -n "''${BLS_PARAMS:-}" ]; then
                  echo "BLS_PARAMS requires BLS_ONLY=true"
                  exit 1
                fi
                if [ -z "''${POOL_MARGIN:-}" ]; then
                  echo "Pool margin is defaulting to 1"
                  POOL_MARGIN="1"
                fi

                if [ -z "''${POOL_PLEDGE:-}" ]; then
                  echo "Pool pledge is defaulting to 10 million ADA"
                  POOL_PLEDGE="10000000000000"
                fi

                if [ -z "''${POOL_COST:-}" ]; then
                  echo "Pool cost is defaulting to 500000000 lovelace"
                  POOL_COST="500000000"
                fi
              fi

            fi

            NO_DEPLOY_DIR="''${NO_DEPLOY_DIR:-$STAKE_POOL_DIR/no-deploy}"
            mkdir -p "$STAKE_POOL_DIR"/deploy "$NO_DEPLOY_DIR"

            NUM_POOLS=$((''${#POOLS[@]}))
            CHANGE_ADDRESS=$(
              "''${CARDANO_CLI_NO_ERA[@]}" latest address build \
                --payment-verification-key-file "$(decrypt_check "$PAYMENT_KEY".vkey)" \
                --testnet-magic "$TESTNET_MAGIC"
            )

            # Build one re-registration certificate per pool, reusing existing keys.
            for ((i=0; i < NUM_POOLS; i++)); do
              POOL_NAME="''${POOLS[$i]}"
              DEPLOY_FILE="$STAKE_POOL_DIR/deploy/$POOL_NAME"
              NO_DEPLOY_FILE="$NO_DEPLOY_DIR/$POOL_NAME"

              # Use the input path directly; never overwrite or copy the supplied certificate.
              if [ -n "''${POOL_REGISTRATION_CERT:-}" ]; then
                continue
              fi

              if [ "''${BLS_ONLY:-false}" = "true" ]; then
                case "''${BLS_SLOT:-}" in
                  "" | next) ;;
                  *) echo "BLS_SLOT must be unset (active) or 'next'"; exit 1 ;;
                esac
                BLS_SUFFIX="''${BLS_SLOT:+-$BLS_SLOT}"
                POOL_ID=$(
                  "''${CARDANO_CLI[@]}" stake-pool id \
                    --cold-verification-key-file "$(decrypt_check "$NO_DEPLOY_FILE-cold.vkey")"
                )
                "''${CARDANO_CLI[@]}" stake-pool bls-registration-certificate online \
                  --testnet-magic "$TESTNET_MAGIC" \
                  --stake-pool-id "$POOL_ID" \
                  "--''${BLS_PARAMS:-current}-params" \
                  --bls-signing-key-file "$(decrypt_check "$DEPLOY_FILE-bls$BLS_SUFFIX.skey")" \
                  --out-file "$POOL_NAME-reregistration.cert"
                continue
              fi

              # Reset per pool so relays/metadata match each pool's own registration.
              METADATA_ARGS=()
              POOL_ARGS=()

              if [ -n "''${POOL_METADATA_BASE_URL:-}" ]; then
                # Pool metadata is one file per group, named <group>.json, where
                # the group is the pool name's first dash-delimited token, e.g.
                # leios1-bp-a-1 -> leios1.json. Pools are (re-)registered one
                # group at a time with their own STAKE_POOL_DIR=secrets/groups/
                # <group> (see docs/explain/new-pool.md -- batching would share
                # owner/reward secrets), so this maps the run's pool to its file.
                POOL_METADATA_URL="$POOL_METADATA_BASE_URL/''${POOL_NAME%%-*}.json"
                POOL_METADATA_HASH=$(curl --silent "$POOL_METADATA_URL"|"''${CARDANO_CLI_NO_ERA[@]}" latest stake-pool metadata-hash --pool-metadata-file /dev/stdin)
                METADATA_ARGS+=("--metadata-url" "$POOL_METADATA_URL" "--metadata-hash" "$POOL_METADATA_HASH")
              elif [ -n "''${POOL_METADATA_URL:-}" ]; then
                POOL_METADATA_HASH=$(curl --silent "$POOL_METADATA_URL"|"''${CARDANO_CLI_NO_ERA[@]}" latest stake-pool metadata-hash --pool-metadata-file /dev/stdin)
                METADATA_ARGS+=("--metadata-url" "$POOL_METADATA_URL" "--metadata-hash" "$POOL_METADATA_HASH")
              fi

              if [ -n "''${POOL_RELAY:-}" ]; then
                POOL_ARGS+=(--single-host-pool-relay "$POOL_RELAY")
              fi

              if [ -n "''${POOL_RELAY_PORT:-}" ]; then
                POOL_ARGS+=(--pool-relay-port "$POOL_RELAY_PORT")
              fi

              # Optionally add this pool's BLS key (Leios/dijkstra). Empty unless
              # USE_BLS=true; only the dijkstra cert command below receives it.
              #
              # BLS_SLOT selects which key goes on chain:
              #   unset/"" for the active key (...-bls.skey)
              #   "next" for the rotation key (...-bls-next.skey)
              #
              # Registering a rotation uses BLS_SLOT=next here; pair with
              # job-rotate-stake-pool-bls-keys to promote it after activation.
              BLS_ARGS=()
              if [ "''${USE_BLS:-false}" = "true" ]; then
                case "''${BLS_SLOT:-}" in
                  "" | next) ;;
                  *) echo "BLS_SLOT must be unset (active) or 'next', got: ''${BLS_SLOT:-}"; exit 1 ;;
                esac
                BLS_SUFFIX="''${BLS_SLOT:+-$BLS_SLOT}"
                bls_envelope_normalize "$DEPLOY_FILE-bls$BLS_SUFFIX.skey"
                bls_envelope_normalize "$DEPLOY_FILE-bls$BLS_SUFFIX.vkey"
                BLS_ARGS+=(--bls-signing-key-file "$(bls_key_arg "$DEPLOY_FILE-bls$BLS_SUFFIX.skey")")
              fi

              if [ "''${ERA_CMD:-alonzo}" != "conway" ] && [ "''${ERA_CMD:-alonzo}" != "dijkstra" ]; then
                "''${CARDANO_CLI_COMPAT[@]}" stake-pool registration-certificate \
                  --testnet-magic "$TESTNET_MAGIC" \
                  --cold-verification-key-file "$(decrypt_check "$NO_DEPLOY_FILE"-cold.vkey)" \
                  --pool-cost "$POOL_COST" \
                  --pool-margin "$POOL_MARGIN" \
                  --pool-owner-stake-verification-key-file "$(decrypt_check "$NO_DEPLOY_FILE"-owner-stake.vkey)" \
                  --pool-pledge "$POOL_PLEDGE" \
                  "''${POOL_ARGS[@]}" \
                  --pool-reward-account-verification-key-file "$(decrypt_check "$NO_DEPLOY_FILE"-reward-stake.vkey)" \
                  --vrf-verification-key-file "$(decrypt_check "$DEPLOY_FILE"-vrf.vkey)" \
                  "''${METADATA_ARGS[@]}" \
                  --out-file "$POOL_NAME"-reregistration.cert
              else
                "''${CARDANO_CLI[@]}" stake-pool registration-certificate \
                  --testnet-magic "$TESTNET_MAGIC" \
                  --cold-verification-key-file "$(decrypt_check "$NO_DEPLOY_FILE"-cold.vkey)" \
                  --pool-cost "$POOL_COST" \
                  --pool-margin "$POOL_MARGIN" \
                  --pool-owner-stake-verification-key-file "$(decrypt_check "$NO_DEPLOY_FILE"-owner-stake.vkey)" \
                  --pool-pledge "$POOL_PLEDGE" \
                  "''${POOL_ARGS[@]}" \
                  --pool-reward-account-verification-key-file "$(decrypt_check "$NO_DEPLOY_FILE"-reward-stake.vkey)" \
                  --vrf-verification-key-file "$(decrypt_check "$DEPLOY_FILE"-vrf.vkey)" \
                  "''${BLS_ARGS[@]}" \
                  "''${METADATA_ARGS[@]}" \
                  --out-file "$POOL_NAME"-reregistration.cert
              fi
            done

            # Generate transaction: fee only, no deposits and no pledge outputs.
            if [ -z "''${UTXO:-}" ]; then
              # Select the smallest lovelace-only input leaving at least 5 ADA change.
              UTXO=$(
                "''${CARDANO_CLI_LATEST[@]}" query utxo \
                  --address "$CHANGE_ADDRESS" \
                  --testnet-magic "$TESTNET_MAGIC" \
                  --output-json \
                | jq -ec --argjson required "$((FEE + 5000000))" '
                    to_entries
                    | map(select((.value.value | length == 1) and .value.value.lovelace >= $required))
                    | min_by(.value.value.lovelace)
                    | . // error("No lovelace-only UTxO covers the fee plus 5 ADA (need \($required) lovelace)")
                    | {txin: .key, amount: .value.value.lovelace}'
              )
            fi

            TXIN=$(jq -r '.txin' <<< "$UTXO")
            TXVAL=$(jq -r '.amount' <<< "$UTXO")
            CHANGE=$((TXVAL - FEE))

            BUILD_TX_ARGS=()
            SIGN_TX_ARGS=()

            for ((i=0; i < NUM_POOLS; i++)); do
              POOL_NAME="''${POOLS[$i]}"
              NO_DEPLOY_FILE="$NO_DEPLOY_DIR/$POOL_NAME"

              BUILD_TX_ARGS+=("--certificate-file" "''${POOL_REGISTRATION_CERT:-$POOL_NAME-reregistration.cert}")
              # A pool registration cert must be witnessed by the operator (cold)
              # and by every declared owner (owner stake). No reward-stake or
              # stake-address witness: those are already registered.
              SIGN_TX_ARGS+=("--signing-key-file" "$(decrypt_check "$NO_DEPLOY_FILE-cold.skey")")
              SIGN_TX_ARGS+=("--signing-key-file" "$(decrypt_check "$NO_DEPLOY_FILE-owner-stake.skey")")
            done

            if [ "''${ERA_CMD:-alonzo}" != "conway" ] && [ "''${ERA_CMD:-alonzo}" != "dijkstra" ]; then
              "''${CARDANO_CLI_COMPAT[@]}" transaction signed-transaction \
                --tx-in "$TXIN" \
                --tx-out "$CHANGE_ADDRESS+$CHANGE" \
                --fee "$FEE" \
                --signing-key-file "$(decrypt_check "$PAYMENT_KEY".skey)" \
                "''${BUILD_TX_ARGS[@]}" \
                "''${SIGN_TX_ARGS[@]}" \
                --out-file "''${POOLS[0]}"-tx-pool-rereg.txsigned
            else
              "''${CARDANO_CLI[@]}" transaction build-raw \
                --tx-in "$TXIN" \
                --tx-out "$CHANGE_ADDRESS+$CHANGE" \
                --fee "$FEE" \
                "''${BUILD_TX_ARGS[@]}" \
                --out-file "''${POOLS[0]}"-tx-pool-rereg.txbody

              "''${CARDANO_CLI[@]}" transaction sign \
                --tx-body-file "''${POOLS[0]}"-tx-pool-rereg.txbody \
                --out-file "''${POOLS[0]}"-tx-pool-rereg.txsigned \
                --signing-key-file "$(decrypt_check "$PAYMENT_KEY".skey)" \
                "''${SIGN_TX_ARGS[@]}"
            fi

            if [ "''${SUBMIT_TX:-true}" = "true" ]; then
              "''${CARDANO_CLI_NO_ERA[@]}" latest transaction submit --testnet-magic "$TESTNET_MAGIC" --tx-file "''${POOLS[0]}"-tx-pool-rereg.txsigned
            fi
          '';
        };

        job-retire-bootstrap-pool = writeShellApplication {
          name = "job-retire-bootstrap-pool";
          runtimeInputs = stdPkgs;
          text = ''
            # Inputs:
            #   [$DEBUG]
            #   [$BOOTSTRAP_POOL_DIR]
            #   [$BOOTSTRAP_POOL_COLD_KEY]
            #   [$BOOTSTRAP_POOL_PAYMENT_KEY]
            #   [$BOOTSTRAP_POOL_STAKING_KEY]
            #   [$EPOCH]
            #   [$ERA_CMD]
            #   [$FEE]
            #   $RICH_KEY
            #   [$SUBMIT_TX]
            #   $TESTNET_MAGIC
            #   [$UNSTABLE]
            #   [$USE_DECRYPTION]
            #   [$USE_SHELL_BINS]
            #   [$UTXO]

            [ -n "''${DEBUG:-}" ] && set -x

            EPOCH=''${EPOCH:-1}
            BOOTSTRAP_POOL_DIR=''${BOOTSTRAP_POOL_DIR:-bootstrap-pool}

            [ -z "''${BOOTSTRAP_POOL_COLD_KEY:-}" ] && BOOTSTRAP_POOL_COLD_KEY="$BOOTSTRAP_POOL_DIR/cold"
            [ -z "''${BOOTSTRAP_POOL_PAYMENT_KEY:-}" ] && BOOTSTRAP_POOL_PAYMENT_KEY="$BOOTSTRAP_POOL_DIR/payment"
            [ -z "''${BOOTSTRAP_POOL_STAKING_KEY:-}" ] && BOOTSTRAP_POOL_STAKING_KEY="$BOOTSTRAP_POOL_DIR/staking"

            if [ -z "''${FEE:-}" ]; then
              echo "Fee for retiring the bootstrap pool tx is defaulting to 300000 lovelace"
              FEE="300000"
            fi

            ${secretsFns}
            ${selectCardanoCli}

            # There is only a single shelley delegator UTxO created as part of
            # the job-gen-custom-node-config-data-ng workflow.
            if [ -z "''${UTXO:-}" ]; then
              UTXO=$(
                "''${CARDANO_CLI[@]}" query utxo \
                  --address "$(eval cat "$(decrypt_check "$BOOTSTRAP_POOL_PAYMENT_KEY.addr")")" \
                  --testnet-magic "$TESTNET_MAGIC" \
                | jq -r '[to_entries[]
                  | {"txin": .key, "address": .value.address, "amount": .value.value.lovelace}][0]'
              )
            fi
            TXIN=$(jq -r '.txin' <<< "$UTXO")
            TXVAL=$(jq -r '.amount' <<< "$UTXO")
            CHANGE=$((TXVAL - FEE))
            CHANGE_ADDRESS=$(eval cat "$(decrypt_check "$RICH_KEY.addr")")

            # Apparently, the genesis-declared delegator stake key cannot be
            # registered, deregistered or have rewards withdrawn, so we
            # simply transfer the existing UTxO associated with the payment
            # address and leave the typically small amount of rewards behind.
            "''${CARDANO_CLI[@]}" stake-pool deregistration-certificate \
              --cold-verification-key-file "$(decrypt_check "$BOOTSTRAP_POOL_COLD_KEY.vkey")" \
              --epoch "$EPOCH" \
              --out-file pool-dereg.cert

            "''${CARDANO_CLI[@]}" transaction build-raw \
              --tx-in "$TXIN" \
              --certificate-file pool-dereg.cert \
              --fee "$FEE" \
              --tx-out "$CHANGE_ADDRESS+$CHANGE" \
              --out-file retire-bootstrap.txbody

            "''${CARDANO_CLI[@]}" transaction sign \
              --tx-body-file retire-bootstrap.txbody \
              --signing-key-file "$(decrypt_check "$BOOTSTRAP_POOL_COLD_KEY.skey")" \
              --signing-key-file "$(decrypt_check "$BOOTSTRAP_POOL_PAYMENT_KEY.skey")" \
              --signing-key-file "$(decrypt_check "$BOOTSTRAP_POOL_STAKING_KEY.skey")" \
              --out-file retire-bootstrap.txsigned

            if [ "''${SUBMIT_TX:-true}" = "true" ]; then
              "''${CARDANO_CLI[@]}" transaction submit --testnet-magic "$TESTNET_MAGIC" --tx-file retire-bootstrap.txsigned
            fi
          '';
        };

        job-rotate-kes-pools = writeShellApplication {
          name = "job-rotate-kes-pools";
          runtimeInputs = stdPkgs;
          text = ''
            # Inputs:
            #   $CURRENT_KES_PERIOD
            #   [$DEBUG]
            #   [$ERA_CMD]
            #   [$NO_DEPLOY_DIR]
            #   $POOL_NAMES
            #   $STAKE_POOL_DIR
            #   [$UNSTABLE]
            #   [$USE_DECRYPTION]
            #   [$USE_ENCRYPTION]
            #   [$USE_SHELL_BINS]

            [ -n "''${DEBUG:-}" ] && set -x

            ${secretsFns}
            ${selectCardanoCli}

            if [ -z "''${POOL_NAMES:-}" ]; then
              echo "Pool names must be provided as a space delimited string via POOL_NAMES env var"
              exit 1
            elif [ -n "''${POOL_NAMES:-}" ]; then
              read -r -a POOLS <<< "$POOL_NAMES"
            fi

            NO_DEPLOY_DIR="''${NO_DEPLOY_DIR:-$STAKE_POOL_DIR/no-deploy}"
            mkdir -p "$STAKE_POOL_DIR"/deploy "$NO_DEPLOY_DIR"

            for ((i=0; i < ''${#POOLS[@]}; i++)); do
              POOL_NAME="''${POOLS[$i]}"
              DEPLOY_FILE="$STAKE_POOL_DIR/deploy/$POOL_NAME"
              NO_DEPLOY_FILE="$NO_DEPLOY_DIR/$POOL_NAME"

              # The cardano-cli cmd for node 8.7.2 will append to the skey if the file already exists
              rm "$DEPLOY_FILE"-kes.{skey,vkey}

              "''${CARDANO_CLI[@]}" node key-gen-KES \
                --signing-key-file "$DEPLOY_FILE"-kes.skey \
                --verification-key-file "$DEPLOY_FILE"-kes.vkey

              "''${CARDANO_CLI[@]}" node issue-op-cert \
                --kes-verification-key-file "$DEPLOY_FILE"-kes.vkey \
                --cold-signing-key-file "$(decrypt_check "$NO_DEPLOY_FILE"-cold.skey)" \
                --operational-certificate-issue-counter-file "$(decrypt_check "$NO_DEPLOY_FILE"-cold.counter)" \
                --kes-period "$CURRENT_KES_PERIOD" \
                --out-file "$DEPLOY_FILE".opcert

              chmod 0600 "$DEPLOY_FILE"{.opcert,-kes.skey,-kes.vkey}

              encrypt_check "$DEPLOY_FILE"-kes.skey
              encrypt_check "$DEPLOY_FILE"-kes.vkey
              encrypt_check "$DEPLOY_FILE".opcert

              # Generate bulk creds file for single pool use
              (for FILE in "$DEPLOY_FILE"{.opcert,-vrf.skey,-kes.skey}; do
                eval cat "$(decrypt_check "$FILE")"
              done) \
                | jq -s \
                | jq -s \
                > "$DEPLOY_FILE"-bulk.creds

              encrypt_check "$DEPLOY_FILE"-bulk.creds
            done

            # Generate bulk creds for all pools in the pool names
            (for ((i=0; i < ''${#POOLS[@]}; i++)); do
              (for FILE in "$STAKE_POOL_DIR/deploy/''${POOLS[$i]}"{.opcert,-vrf.skey,-kes.skey}; do
                eval cat "$(decrypt_check "$FILE")"
              done) | jq -s
            done) | jq -s > "$NO_DEPLOY_DIR/bulk.creds.pools.json"

            encrypt_check "$NO_DEPLOY_DIR/bulk.creds.pools.json"
          '';
        };

        job-move-genesis-utxo = writeShellApplication {
          name = "job-move-genesis-utxo";
          runtimeInputs = stdPkgs;
          text = ''
            # Inputs:
            #   $BYRON_SIGNING_KEY
            #   [$BYRON_UTXO]
            #   [$DEBUG]
            #   [$ERA] (deprecated `--$ERA-era` flag)
            #   [$ERA_CMD]
            #   $PAYMENT_KEY
            #   [$SUBMIT_TX]
            #   $TESTNET_MAGIC
            #   [$UNSTABLE]
            #   [$USE_DECRYPTION]
            #   [$USE_SHELL_BINS]

            [ -n "''${DEBUG:-}" ] && set -x

            ${secretsFns}
            ${selectCardanoCli}

            if [ -z "''${BYRON_UTXO:-}" ]; then
              BYRON_UTXO=$(
                "''${CARDANO_CLI_NO_ERA[@]}" latest query utxo \
                  --whole-utxo \
                  --testnet-magic "$TESTNET_MAGIC" \
                | jq '
                  to_entries[]
                  | {"txin": .key, "address": .value.address, "amount": .value.value.lovelace}
                  | select(.amount > 0)
                '
              )
            fi

            FEE=200000
            SUPPLY=$(echo "$BYRON_UTXO" | jq -r '.amount - 200000')
            BYRON_ADDRESS=$(echo "$BYRON_UTXO" | jq -r '.address')

            PAYMENT_ADDRESS=$(
              "''${CARDANO_CLI_NO_ERA[@]}" latest address build \
                --payment-verification-key-file "$(decrypt_check "$PAYMENT_KEY".vkey)" \
                --testnet-magic "$TESTNET_MAGIC"
            )
            TXIN=$(echo "$BYRON_UTXO" | jq -r '.txin')

            if [ "''${ERA_CMD:-alonzo}" != "conway" ] && [ "''${ERA_CMD:-alonzo}" != "dijkstra" ]; then
              "''${CARDANO_CLI_COMPAT[@]}" transaction signed-transaction \
                --tx-in "$TXIN" \
                --tx-out "$PAYMENT_ADDRESS+$SUPPLY" \
                --fee "$FEE" \
                --signing-key-file "$(decrypt_check "$BYRON_SIGNING_KEY")" \
                --out-file tx-byron.txsigned
            else
              "''${CARDANO_CLI[@]}" transaction build-raw ''${ERA:+$ERA} \
                --tx-in "$TXIN" \
                --tx-out "$PAYMENT_ADDRESS+$SUPPLY" \
                --fee "$FEE" \
                --out-file tx-byron.txbody

              "''${CARDANO_CLI[@]}" transaction sign \
                --tx-body-file tx-byron.txbody \
                --out-file tx-byron.txsigned \
                --address "$BYRON_ADDRESS" \
                --signing-key-file "$(decrypt_check "$BYRON_SIGNING_KEY")"
            fi

            if [ "''${SUBMIT_TX:-true}" = "true" ]; then
              "''${CARDANO_CLI_NO_ERA[@]}" latest transaction submit --testnet-magic "$TESTNET_MAGIC" --tx-file tx-byron.txsigned
            fi
          '';
        };

        job-update-proposal-generic = writeShellApplication {
          name = "job-update-proposal-generic";
          runtimeInputs = stdPkgs;
          text = ''
            # Inputs:
            #   [$DEBUG]
            #   [$ERA] (deprecated `--$ERA-era` flag)
            #   [$ERA_CMD]
            #   $KEY_DIR
            #   [$MAJOR_VERSION]
            #   $NUM_GENESIS_KEYS
            #   $PAYMENT_KEY
            #   $PROPOSAL_ARGS[]
            #   [$SUBMIT_TX]
            #   $TESTNET_MAGIC
            #   [$UNSTABLE]
            #   [$USE_DECRYPTION]
            #   [$USE_SHELL_BINS]

            [ -n "''${DEBUG:-}" ] && set -x

            ${secretsFns}
            ${selectCardanoCli}

            if [ "$#" -eq 0 ]; then
              echo "Generic update proposal args must be provided as cli args in the pattern:"
              echo "nix run .#job-update-proposal-generic -- \"\''${PROPOSAL_ARGS[@]}\""
              exit 1
            fi
            PROPOSAL_ARGS=("$@")
            ${updateProposalTemplate}
          '';
        };

        job-update-proposal-d = writeShellApplication {
          name = "job-update-proposal-d";
          runtimeInputs = stdPkgs;
          text = ''
            # Inputs:
            #   [$DEBUG]
            #   $D_VALUE
            #   [$ERA] (deprecated `--$ERA-era` flag)
            #   [$ERA_CMD]
            #   $KEY_DIR
            #   $NUM_GENESIS_KEYS
            #   $PAYMENT_KEY
            #   [$SUBMIT_TX]
            #   $TESTNET_MAGIC
            #   [$UNSTABLE]
            #   [$USE_DECRYPTION]
            #   [$USE_SHELL_BINS]

            [ -n "''${DEBUG:-}" ] && set -x

            ${secretsFns}
            ${selectCardanoCli}

            PROPOSAL_ARGS=(
              "--decentralization-parameter" "$D_VALUE"
            )
            ${updateProposalTemplate}
          '';
        };

        job-update-proposal-hard-fork = writeShellApplication {
          name = "job-update-proposal-hard-fork";
          runtimeInputs = stdPkgs;
          text = ''
            # Inputs:
            #   [$DEBUG]
            #   [$ERA] (deprecated `--$ERA-era` flag)
            #   [$ERA_CMD]
            #   $KEY_DIR
            #   $MAJOR_VERSION
            #   $NUM_GENESIS_KEYS
            #   $PAYMENT_KEY
            #   [$SUBMIT_TX]
            #   $TESTNET_MAGIC
            #   [$UNSTABLE]
            #   [$USE_DECRYPTION]
            #   [$USE_SHELL_BINS]

            [ -n "''${DEBUG:-}" ] && set -x

            ${secretsFns}
            ${selectCardanoCli}

            PROPOSAL_ARGS=(
              "--protocol-major-version" "$MAJOR_VERSION"
              "--protocol-minor-version" "0"
            )
            ${updateProposalTemplate}
          '';
        };

        job-update-proposal-cost-model = writeShellApplication {
          name = "job-update-proposal-cost-model";
          runtimeInputs = stdPkgs;
          text = ''
            # Inputs:
            #   $COST_MODEL
            #   [$DEBUG]
            #   [$ERA] (deprecated `--$ERA-era` flag)
            #   [$ERA_CMD]
            #   $KEY_DIR
            #   $NUM_GENESIS_KEYS
            #   $PAYMENT_KEY
            #   [$SUBMIT_TX]
            #   $TESTNET_MAGIC
            #   [$UNSTABLE]
            #   [$USE_DECRYPTION]
            #   [$USE_ENCRYPTION]
            #   [$USE_SHELL_BINS]

            [ -n "''${DEBUG:-}" ] && set -x

            ${secretsFns}
            ${selectCardanoCli}

            PROPOSAL_ARGS=(
              "--cost-model-file" "$COST_MODEL"
            )
            ${updateProposalTemplate}
          '';
        };

        job-update-proposal-mainnet-params = writeShellApplication {
          name = "job-update-proposal-mainnet-params";
          runtimeInputs = stdPkgs;
          text = ''
            # Inputs:
            #   [$DEBUG]
            #   [$ERA] (deprecated `--$ERA-era` flag)
            #   [$ERA_CMD]
            #   $KEY_DIR
            #   $NUM_GENESIS_KEYS
            #   $PAYMENT_KEY
            #   [$SUBMIT_TX]
            #   $TESTNET_MAGIC
            #   [$UNSTABLE]
            #   [$USE_DECRYPTION]
            #   [$USE_SHELL_BINS]

            [ -n "''${DEBUG:-}" ] && set -x

            ${secretsFns}
            ${selectCardanoCli}

            PROPOSAL_ARGS=(
              "--max-block-body-size" "90112"
              "--number-of-pools" "500"
              "--max-block-execution-units" '(20000000000,62000000)'
              "--max-tx-execution-units" '(10000000000,14000000)'
            )
            ${updateProposalTemplate}
          '';
        };

        job-submit-gov-action = writeShellApplication {
          name = "job-submit-gov-action";
          runtimeInputs = stdPkgs;
          text = ''
            # Inputs:
            #   [$ACTION]
            #   [$DEBUG]
            #   [$COLLATERAL]
            #   [$ERA_CMD]
            #   [$GOV_ACTION_DEPOSIT]
            #   $PAYMENT_KEY
            #   $PROPOSAL_ARGS
            #   [$PROPOSAL_HASH]
            #   [$PROPOSAL_URL]
            #   [$SCRIPT_FILE]
            #   [$SCRIPT_FILE_URL]
            #   $STAKE_KEY
            #   [$SUBMIT_TX]
            #   $TESTNET_MAGIC
            #   [$UNSTABLE]
            #   [$USE_DECRYPTION]
            #   [$USE_GUARDRAILS]
            #   [$USE_SHELL_BINS]

            [ -n "''${DEBUG:-}" ] && set -x

            ${secretsFns}
            ${selectCardanoCli}

            BUILD_TX_ARGS=()
            SIGN_TX_ARGS=()

            ACTION=''${ACTION:-"create-constitution"}
            GOV_ACTION_DEPOSIT=''${GOV_ACTION_DEPOSIT:-"50000000000"}
            COLLATERAL=''${COLLATERAL:-"10000000"}
            PROPOSAL_ARGS=("$@")

            # From:
            # cardano-cli hash anchor-data --file-text <(curl -sL https://tinyurl.com/3wrwb2as)
            PROPOSAL_HASH=''${PROPOSAL_HASH:-"52e69500a92d80f2126c836a4903dc582006709f004cf7a28ed648f732dff8d2"}
            PROPOSAL_URL=''${PROPOSAL_URL:-"https://tinyurl.com/3wrwb2as"}

            WITNESSES=2
            DEPOSIT_STAKE_KEY_ARGS=("--deposit-return-stake-verification-key-file" "$(decrypt_check "$STAKE_KEY".vkey)")

            CHANGE_ADDRESS=$(
              "''${CARDANO_CLI_NO_ERA[@]}" latest address build \
                --payment-verification-key-file "$(decrypt_check "$PAYMENT_KEY".vkey)" \
                --testnet-magic "$TESTNET_MAGIC"
            )

            ACTION_ARGS+=()
            if [ -n "''${USE_GUARDRAILS:-}" ]; then
              if [ -z "''${SCRIPT_FILE:-}" ] && [ -z "''${SCRIPT_FILE_URL:-}" ]; then
                case "$TESTNET_MAGIC" in
                  ${toString networks.mainnet.magic})
                    SCRIPT_FILE_URL="https://book.play.dev.cardano.org/environments/mainnet/guardrails-script.plutus"
                    ;;
                  ${toString networks.preprod.magic})
                    SCRIPT_FILE_URL="https://book.play.dev.cardano.org/environments/preprod/guardrails-script.plutus"
                    ;;
                  ${toString networks.preview.magic})
                    SCRIPT_FILE_URL="https://book.play.dev.cardano.org/environments/preview/guardrails-script.plutus"
                    ;;
                  *)
                    echo "Testnet magic of $TESTNET_MAGIC not recognized.  Please set the SCRIPT_FILE_URL var."
                    exit 1
                esac
              fi

              if [[ "$ACTION" =~ ^(create-constitution|create-protocol-parameters-update|create-treasury-withdrawal)$ ]]; then
                # For create-constitution, this declares the new guardrails hash;
                # the new script is not executed when submitting the proposal.
                # For parameter updates and treasury withdrawals, the script must
                # match the current constitution and is also supplied as a witness.
                if [ -n "''${SCRIPT_FILE:-}" ]; then
                  CONSTITUTION_SCRIPT=$("''${CARDANO_CLI_NO_ERA[@]}" latest transaction policyid --script-file "$SCRIPT_FILE")
                else
                  CONSTITUTION_SCRIPT=$("''${CARDANO_CLI_NO_ERA[@]}" latest transaction policyid --script-file <(curl -sL "$SCRIPT_FILE_URL"))
                fi

                ACTION_ARGS+=("--constitution-script-hash" "$CONSTITUTION_SCRIPT")
              fi
            fi

            "''${CARDANO_CLI_LATEST[@]}" governance action "$ACTION" \
              --testnet \
              "''${DEPOSIT_STAKE_KEY_ARGS[@]}" \
              --governance-action-deposit "$GOV_ACTION_DEPOSIT" \
              --anchor-url "$PROPOSAL_URL" \
              --anchor-data-hash "$PROPOSAL_HASH" \
              "''${ACTION_ARGS[@]}" \
              "''${PROPOSAL_ARGS[@]}" \
              --out-file "$ACTION".action

            # Generate transaction
            UTXO=$(
              "''${CARDANO_CLI_NO_ERA[@]}" latest query utxo \
                --address "$CHANGE_ADDRESS" \
                --testnet-magic "$TESTNET_MAGIC"
            )

            TXIN=$(jq -r '(to_entries | sort_by(.value.value.lovelace) | reverse)[0].key' <<< "$UTXO")

            # Only these actions execute guardrails and need script collateral.
            if [ -n "''${USE_GUARDRAILS:-}" ] && [[ "$ACTION" =~ ^(create-protocol-parameters-update|create-treasury-withdrawal)$ ]]; then
              TXIN_COLLATERAL=$(
                jq -r --arg txin "$TXIN" --arg collateral "$COLLATERAL" \
                  'to_entries
                    | map(select(.value.value.lovelace > ($collateral | tonumber)))
                    | map(select(.key != $txin))
                    | sort_by(.value.value.lovelace)[0].key
                  ' <<< "$UTXO"
              )

              BUILD_TX_ARGS+=("--tx-in-collateral" "$TXIN_COLLATERAL")

              if [ -n "''${SCRIPT_FILE:-}" ]; then
                BUILD_TX_ARGS+=("--proposal-script-file" "$SCRIPT_FILE")
              else
                BUILD_TX_ARGS+=("--proposal-script-file" "<(curl -sL \"$SCRIPT_FILE_URL\")")
              fi

              BUILD_TX_ARGS+=("--proposal-redeemer-value" "{}")
            fi

            # Generate arrays needed for build/sign commands
            BUILD_TX_ARGS+=("--proposal-file" "$ACTION".action)
            SIGN_TX_ARGS+=("--signing-key-file" "$(decrypt_check "$STAKE_KEY".skey)")

            "''${CARDANO_CLI_LATEST[@]}" transaction build \
              --tx-in "$TXIN" \
              --change-address "$CHANGE_ADDRESS" \
              --witness-override "$WITNESSES" \
              "''${BUILD_TX_ARGS[@]}" \
              --testnet-magic "$TESTNET_MAGIC" \
              --out-file tx-"$ACTION".txbody

            "''${CARDANO_CLI_LATEST[@]}" transaction sign \
              --tx-body-file tx-"$ACTION".txbody \
              --out-file tx-"$ACTION".txsigned \
              --signing-key-file "$(decrypt_check "$PAYMENT_KEY".skey)" \
              "''${SIGN_TX_ARGS[@]}"

            if [ "''${SUBMIT_TX:-true}" = "true" ]; then
              "''${CARDANO_CLI_NO_ERA[@]}" latest transaction submit --testnet-magic "$TESTNET_MAGIC" --tx-file tx-"$ACTION".txsigned
            fi
          '';
        };

        job-submit-vote = writeShellApplication {
          name = "job-submit-vote";
          runtimeInputs = stdPkgs;
          text = ''
            # Inputs:
            #   $ACTION_TX_ID
            #   [$DEBUG]
            #   [$ERA_CMD]
            #   $DECISION
            #   $PAYMENT_KEY
            #   $ROLE
            #   $TESTNET_MAGIC
            #   $VOTE_KEY
            #   [SUBMIT_TX]
            #   VOTE_ARGS[]
            #   [$UNSTABLE]
            #   [$USE_DECRYPTION]
            #   [$USE_SHELL_BINS]

            [ -n "''${DEBUG:-}" ] && set -x

            ${secretsFns}
            ${selectCardanoCli}

            BUILD_TX_ARGS=()
            SIGN_TX_ARGS=()
            VOTE_ARGS=()

            if [ "$ROLE" = "spo" ]; then
              VOTE_ARGS+=("--cold-verification-key-file" "$(decrypt_check "$VOTE_KEY".vkey)")
            elif [ "$ROLE" = "drep" ]; then
              VOTE_ARGS+=("--drep-verification-key-file" "$(decrypt_check "$VOTE_KEY".vkey)")
            elif [ "$ROLE" = "cc" ]; then
              VOTE_ARGS+=("--cc-hot-verification-key-file" "$(decrypt_check "$VOTE_KEY".vkey)")
            else
              echo "ROLE must be one of: spo, drep or cc"
              exit 1
            fi

            if [ "$DECISION" = "yes" ]; then
              VOTE_ARGS+=("--yes")
            elif [ "$DECISION" = "no" ]; then
              VOTE_ARGS+=("--no")
            elif [ "$DECISION" = "abstain" ]; then
              VOTE_ARGS+=("--abstain")
            else
              echo "DECISION must be one of: yes, no or abstain"
              exit 1
            fi
            VOTE_ARGS+=("--governance-action-tx-id" "$ACTION_TX_ID" "--governance-action-index" "0")

            WITNESSES=2
            CHANGE_ADDRESS=$(
              "''${CARDANO_CLI_NO_ERA[@]}" latest address build \
                --payment-verification-key-file "$(decrypt_check "$PAYMENT_KEY".vkey)" \
                --testnet-magic "$TESTNET_MAGIC"
            )
            # TODO: make work with other actions than constitution
            "''${CARDANO_CLI_LATEST[@]}" governance vote create "''${VOTE_ARGS[@]}" --out-file "$ROLE".vote

            # Generate transaction
            TXIN=$(
              "''${CARDANO_CLI_NO_ERA[@]}" latest query utxo \
                --address "$CHANGE_ADDRESS" \
                --testnet-magic "$TESTNET_MAGIC" \
              | jq -r '(to_entries | sort_by(.value.value.lovelace) | reverse)[0].key'
            )

            # Generate arrays needed for build/sign commands
            BUILD_TX_ARGS+=("--vote-file" "$ROLE".vote)
            SIGN_TX_ARGS+=("--signing-key-file" "$(decrypt_check "$VOTE_KEY".skey)")

            "''${CARDANO_CLI_LATEST[@]}" transaction build \
              --tx-in "$TXIN" \
              --change-address "$CHANGE_ADDRESS" \
              --witness-override "$WITNESSES" \
              "''${BUILD_TX_ARGS[@]}" \
              --testnet-magic "$TESTNET_MAGIC" \
              --out-file tx-vote-"$ROLE".txbody

            "''${CARDANO_CLI_LATEST[@]}" transaction sign \
              --tx-body-file tx-vote-"$ROLE".txbody \
              --out-file tx-vote-"$ROLE".txsigned \
              --signing-key-file "$(decrypt_check "$PAYMENT_KEY".skey)" \
              "''${SIGN_TX_ARGS[@]}"

            if [ "''${SUBMIT_TX:-true}" = "true" ]; then
              "''${CARDANO_CLI_NO_ERA[@]}" latest transaction submit --testnet-magic "$TESTNET_MAGIC" --tx-file tx-vote-"$ROLE".txsigned
            fi
          '';
        };

        job-register-drep = writeShellApplication {
          name = "job-register-drep";
          runtimeInputs = stdPkgs;
          text = ''
            # Inputs:
            #   [$DEBUG]
            #   [$DREP_DEPOSIT]
            #   $STAKE_DEPOSIT
            #   $DREP_DIR
            #   [$ERA_CMD]
            #   $INDEX
            #   $PAYMENT_KEY
            #   [$POOL_DELEG_ID]
            #   [$SUBMIT_TX]
            #   $TESTNET_MAGIC
            #   $VOTING_POWER
            #   [$UNSTABLE]
            #   [$USE_DECRYPTION]
            #   [$USE_ENCRYPTION]
            #   [$USE_SHELL_BINS]

            [ -n "''${DEBUG:-}" ] && set -x

            ${secretsFns}
            ${selectCardanoCli}

            BUILD_TX_ARGS=()

            DREP_DEPOSIT=''${DREP_DEPOSIT:-"0"}
            mkdir -p "$DREP_DIR"

            "''${CARDANO_CLI_NO_ERA[@]}" latest address key-gen \
              --verification-key-file "$DREP_DIR"/pay-"$INDEX".vkey \
              --signing-key-file "$DREP_DIR"/pay-"$INDEX".skey

            "''${CARDANO_CLI_NO_ERA[@]}" latest stake-address key-gen \
              --verification-key-file "$DREP_DIR"/stake-"$INDEX".vkey \
              --signing-key-file "$DREP_DIR"/stake-"$INDEX".skey

            "''${CARDANO_CLI_NO_ERA[@]}" latest governance drep key-gen \
              --verification-key-file "$DREP_DIR"/drep-"$INDEX".vkey \
              --signing-key-file "$DREP_DIR"/drep-"$INDEX".skey

            DREP_ADDRESS=$(
              "''${CARDANO_CLI_NO_ERA[@]}" latest address build \
                --testnet-magic "$TESTNET_MAGIC" \
                --payment-verification-key-file "$DREP_DIR"/pay-"$INDEX".vkey \
                --stake-verification-key-file "$DREP_DIR"/stake-"$INDEX".vkey \
                | tee "$DREP_DIR"/drep-"$INDEX".addr
            )

            "''${CARDANO_CLI_NO_ERA[@]}" latest stake-address build \
              --testnet-magic "$TESTNET_MAGIC" \
              --stake-verification-key-file "$DREP_DIR"/stake-"$INDEX".vkey \
              --out-file "$DREP_DIR"/stake-"$INDEX".addr

            "''${CARDANO_CLI_NO_ERA[@]}" latest address key-hash \
              --payment-verification-key-file "$DREP_DIR"/pay-"$INDEX".vkey \
              --out-file "$DREP_DIR"/pay-"$INDEX".hash

            "''${CARDANO_CLI_NO_ERA[@]}" latest address key-hash \
              --payment-verification-key-file "$DREP_DIR"/stake-"$INDEX".vkey \
              --out-file "$DREP_DIR"/stake-"$INDEX".hash

            "''${CARDANO_CLI_NO_ERA[@]}" latest address key-hash \
              --payment-verification-key-file "$DREP_DIR"/drep-"$INDEX".vkey \
              --out-file "$DREP_DIR"/drep-"$INDEX".hash

            "''${CARDANO_CLI_NO_ERA[@]}" latest governance drep id \
              --drep-verification-key-file "$DREP_DIR"/drep-"$INDEX".vkey \
              --out-file "$DREP_DIR"/drep-"$INDEX".id

            "''${CARDANO_CLI_LATEST[@]}" stake-address registration-certificate \
              --key-reg-deposit-amt "$STAKE_DEPOSIT" \
              --stake-verification-key-file "$DREP_DIR"/stake-"$INDEX".vkey \
              --out-file drep-"$INDEX"-stake.cert

            "''${CARDANO_CLI_LATEST[@]}" governance drep registration-certificate \
              --drep-verification-key-file "$DREP_DIR"/drep-"$INDEX".vkey \
              --key-reg-deposit-amt "$DREP_DEPOSIT" \
              --out-file drep-"$INDEX"-drep.cert

            "''${CARDANO_CLI_LATEST[@]}" stake-address vote-delegation-certificate \
              --stake-verification-key-file "$DREP_DIR"/stake-"$INDEX".vkey \
              --drep-verification-key-file "$DREP_DIR"/drep-"$INDEX".vkey \
              --out-file drep-"$INDEX"-vote-delegation.cert

            if [ -n "''${POOL_DELEG_ID:-}" ]; then
              "''${CARDANO_CLI_LATEST[@]}" stake-address stake-delegation-certificate \
                --stake-verification-key-file "$DREP_DIR"/stake-"$INDEX".vkey \
                --stake-pool-id "$POOL_DELEG_ID" \
                --out-file drep-"$INDEX"-stake-delegation.cert

              BUILD_TX_ARGS+=("--certificate" "drep-$INDEX-stake-delegation.cert")
            fi

            WITNESSES=3
            CHANGE_ADDRESS=$(
              "''${CARDANO_CLI_NO_ERA[@]}" latest address build \
                --payment-verification-key-file "$(decrypt_check "$PAYMENT_KEY".vkey)" \
                --testnet-magic "$TESTNET_MAGIC"
            )

            # Generate transaction
            TXIN=$(
              "''${CARDANO_CLI_NO_ERA[@]}" latest query utxo \
                --address "$CHANGE_ADDRESS" \
                --testnet-magic "$TESTNET_MAGIC" \
              | jq -r '(to_entries | sort_by(.value.value.lovelace) | reverse)[0].key'
            )

            "''${CARDANO_CLI_LATEST[@]}" transaction build \
              --tx-in "$TXIN" \
              --tx-out "$DREP_ADDRESS"+"$VOTING_POWER" \
              --change-address "$CHANGE_ADDRESS" \
              --witness-override "$WITNESSES" \
              --testnet-magic "$TESTNET_MAGIC" \
              --certificate drep-"$INDEX"-stake.cert \
              --certificate drep-"$INDEX"-drep.cert \
              --certificate drep-"$INDEX"-vote-delegation.cert \
              "''${BUILD_TX_ARGS[@]}" \
              --out-file tx-drep-"$INDEX".txbody

            "''${CARDANO_CLI_LATEST[@]}" transaction sign \
              --tx-body-file tx-drep-"$INDEX".txbody \
              --out-file tx-drep-"$INDEX".txsigned \
              --signing-key-file "$(decrypt_check "$PAYMENT_KEY".skey)" \
              --signing-key-file "$DREP_DIR"/stake-"$INDEX".skey \
              --signing-key-file "$DREP_DIR"/drep-"$INDEX".skey

            fd --type file . "$DREP_DIR"/ --exec bash -c 'encrypt_check {}'

            if [ "''${SUBMIT_TX:-true}" = "true" ]; then
              "''${CARDANO_CLI_NO_ERA[@]}" latest transaction submit --testnet-magic "$TESTNET_MAGIC" --tx-file tx-drep-"$INDEX".txsigned
            fi
          '';
        };

        job-register-cc = writeShellApplication {
          name = "job-register-cc";
          runtimeInputs = with pkgs; [coreutils jq];
          text = ''
            # Inputs:
            #   $CC_DIR
            #   [$DEBUG]
            #   [$ERA_CMD]
            #   $INDEX
            #   $PAYMENT_KEY
            #   [$SUBMIT_TX]
            #   $TESTNET_MAGIC
            #   [$UNSTABLE]
            #   [$USE_DECRYPTION]
            #   [$USE_ENCRYPTION]
            #   [$USE_SHELL_BINS]

            [ -n "''${DEBUG:-}" ] && set -x

            ${secretsFns}
            ${selectCardanoCli}

            "''${CARDANO_CLI_LATEST[@]}" governance committee create-hot-key-authorization-certificate \
              --cold-verification-key-file "$(decrypt_check "$CC_DIR"/cc-"$INDEX"-cold.vkey)" \
              --hot-verification-key-file "$(decrypt_check "$CC_DIR"/cc-"$INDEX"-hot.vkey)" \
              --out-file cc-"$INDEX"-reg.cert

            WITNESSES=2
            CHANGE_ADDRESS=$(
              "''${CARDANO_CLI_NO_ERA[@]}" latest address build \
                --payment-verification-key-file "$(decrypt_check "$PAYMENT_KEY".vkey)" \
                --testnet-magic "$TESTNET_MAGIC"
            )

            # Generate transaction
            TXIN=$(
              "''${CARDANO_CLI_NO_ERA[@]}" latest query utxo \
                --address "$CHANGE_ADDRESS" \
                --testnet-magic "$TESTNET_MAGIC" \
              | jq -r '(to_entries | sort_by(.value.value.lovelace) | reverse)[0].key'
            )

            "''${CARDANO_CLI_LATEST[@]}" transaction build \
              --tx-in "$TXIN" \
              --change-address "$CHANGE_ADDRESS" \
              --witness-override "$WITNESSES" \
              --testnet-magic "$TESTNET_MAGIC" \
              --certificate cc-"$INDEX"-reg.cert \
              --out-file tx-cc-"$INDEX".txbody

            "''${CARDANO_CLI_LATEST[@]}" transaction sign \
              --tx-body-file tx-cc-"$INDEX".txbody \
              --out-file tx-cc-"$INDEX".txsigned \
              --signing-key-file "$(decrypt_check "$PAYMENT_KEY".skey)" \
              --signing-key-file "$(decrypt_check "$CC_DIR"/cc-"$INDEX"-cold.skey)"

            fd --type file . "$CC_DIR"/ --exec bash -c 'encrypt_check {}'

            if [ "''${SUBMIT_TX:-true}" = "true" ]; then
              "''${CARDANO_CLI_NO_ERA[@]}" latest transaction submit --testnet-magic "$TESTNET_MAGIC" --tx-file tx-cc-"$INDEX".txsigned
            fi
          '';
        };

        job-gen-keys-cc = writeShellApplication {
          name = "job-register-cc";
          runtimeInputs = with pkgs; [coreutils jq];
          text = ''
            # Inputs:
            #   $CC_DIR
            #   [$DEBUG]
            #   $INDEX
            #   [$UNSTABLE]
            #   [$USE_DECRYPTION]
            #   [$USE_ENCRYPTION]
            #   [$USE_SHELL_BINS]

            [ -n "''${DEBUG:-}" ] && set -x

            ${secretsFns}
            ${selectCardanoCli}

            mkdir -p "$CC_DIR"

            "''${CARDANO_CLI_NO_ERA[@]}" latest governance committee key-gen-cold \
              --verification-key-file "$(decrypt_check "$CC_DIR"/cc-"$INDEX"-cold.vkey)" \
              --signing-key-file "$(decrypt_check "$CC_DIR"/cc-"$INDEX"-cold.skey)"

            "''${CARDANO_CLI_NO_ERA[@]}" latest governance committee key-gen-hot \
              --verification-key-file "$(decrypt_check "$CC_DIR"/cc-"$INDEX"-hot.vkey)" \
              --signing-key-file "$(decrypt-check "$CC_DIR"/cc-"$INDEX"-hot.skey)"
          '';
        };

        job-delegate-drep = writeShellApplication {
          name = "job-delegate-drep";
          runtimeInputs = stdPkgs;
          text = ''
            # Inputs:
            #   [$DEBUG]
            #   $DREP_KEY
            #   [$ERA_CMD]
            #   $PAYMENT_KEY
            #   $STAKE_KEY
            #   [$SUBMIT_TX]
            #   $TESTNET_MAGIC
            #   [$UNSTABLE]
            #   [$USE_DECRYPTION]
            #   [$USE_SHELL_BINS]

            [ -n "''${DEBUG:-}" ] && set -x

            ${secretsFns}
            ${selectCardanoCli}

            "''${CARDANO_CLI_LATEST[@]}" stake-address vote-delegation-certificate \
              --stake-verification-key-file "$(decrypt_check "$STAKE_KEY".vkey)" \
              --drep-verification-key-file "$(decrypt_check "$DREP_KEY".vkey)" \
              --out-file drep-delegation.cert

            WITNESSES=2
            CHANGE_ADDRESS=$(
              "''${CARDANO_CLI_NO_ERA[@]}" latest address build \
                --payment-verification-key-file "$(decrypt_check "$PAYMENT_KEY".vkey)" \
                --testnet-magic "$TESTNET_MAGIC"
            )

            # Generate transaction
            TXIN=$(
              "''${CARDANO_CLI_NO_ERA[@]}" latest query utxo \
                --address "$CHANGE_ADDRESS" \
                --testnet-magic "$TESTNET_MAGIC" \
              | jq -r '(to_entries | sort_by(.value.value.lovelace) | reverse)[0].key'
            )

            "''${CARDANO_CLI_LATEST[@]}" transaction build \
              --tx-in "$TXIN" \
              --change-address "$CHANGE_ADDRESS" \
              --witness-override "$WITNESSES" \
              --testnet-magic "$TESTNET_MAGIC" \
              --certificate drep-delegation.cert \
              --out-file tx-drep-delegation.txbody

            "''${CARDANO_CLI_LATEST[@]}" transaction sign \
              --tx-body-file tx-drep-delegation.txbody \
              --out-file tx-drep-delegation.txsigned \
              --signing-key-file "$(decrypt_check "$PAYMENT_KEY".skey)" \
              --signing-key-file "$(decrypt_check "$STAKE_KEY".skey)"

            if [ "''${SUBMIT_TX:-true}" = "true" ]; then
              "''${CARDANO_CLI_NO_ERA[@]}" latest transaction submit --testnet-magic "$TESTNET_MAGIC" --tx-file tx-drep-delegation.txsigned
            fi
          '';
        };
      };
    });
  };
}
