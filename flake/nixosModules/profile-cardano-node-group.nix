# nixosModule: profile-cardano-node-group
#
# TODO: Move this to a docs generator
#
# Attributes available on nixos module import:
#   config.services.cardano-node.totalCpuCount
#   config.services.cardano-node.totalMaxHeapSizeMiB
#   config.services.mithril-client.enable
#   config.services.mithril-client.aggregatorEndpointUrl
#   config.services.mithril-client.allowedAncillary
#   config.services.mithril-client.allowedNetworks
#   config.services.mithril-client.genesisVerificationKey
#   config.services.mithril-client.snapshotDigest
#   config.services.mithril-client.verifyingPools
#   config.services.mithril-client.verifySnapshotSignature
#
# Tips:
#   * This is a cardano-node add-on to the upstream cardano-node nixos service module
#   * This module assists with group deployments
#   * The upstream cardano-node and cardano-tracer nixos service modules should still be imported separately
#     * Even if cardano-tracer is not used, the module still should be imported
#       to avoid infinite recursion as it is an integral part of the new tracing
#       system
{
  self,
  moduleWithSystem,
  ...
}: {
  flake.nixosModules.profile-cardano-node-group = moduleWithSystem ({
    config,
    self',
    ...
  }: nixos @ {
    pkgs,
    lib,
    name,
    nodeResources,
    ...
  }: let
    inherit (builtins) elem fromJSON isString readFile;
    inherit (lib) boolToString concatStringsSep flatten foldl' getExe min mkDefault mkForce mkIf mkOption optional optionalAttrs optionalString range recursiveUpdate types versionAtLeast;
    inherit (types) bool float ints listOf oneOf str;
    inherit (nodeResources) cpuCount memMiB;

    inherit (nixos.config.cardano-parts.cluster.group.meta) environmentName;
    inherit (nixos.config.cardano-parts.perNode.lib) cardanoLib;
    inherit (nixos.config.cardano-parts.perNode.meta) cardanoNodePort cardanoNodePrometheusExporterPort hostAddr hostAddrIpv6 nodeId;
    inherit (nixos.config.cardano-parts.perNode.pkgs) cardano-cli cardano-node cardano-node-pkgs cardano-tracer mithril-client-cli;
    inherit (cardanoLib) mkEdgeTopology mkEdgeTopologyP2P;
    inherit (cardanoLib.environments.${environmentName}.${nodeConfigGenesis}) ByronGenesisFile ShelleyGenesisFile;
    inherit (opsLib) mithrilAllowedAncillaryNetworks mithrilAllowedNetworks mithrilVerifyingPools;
    inherit ((fromJSON (readFile ByronGenesisFile)).protocolConsts) protocolMagic;
    inherit (fromJSON (readFile ShelleyGenesisFile)) slotsPerKESPeriod;

    # Remove this usage once legacy tracing is dropped from node
    nodeConfigGenesis =
      if cardanoLib.environments.${environmentName} ? nodeConfig
      then "nodeConfig"
      else "nodeConfigLegacy";

    opsLib = self.cardano-parts.lib.opsLib pkgs;

    numCeil = num: ceiling:
      if num < ceiling
      then num
      else ceiling;

    numFloor = num: floor:
      if num > floor
      then num
      else floor;

    # Ensure that cores per instance are between 2 and 8 inclusive, beyond
    # which performance may degrade or cores are likely needed for other
    # software.  Generally, hyperthreads are counted if present, although this
    # depends on the provider that is reporting data to cpuCount.  It is, for
    # example, true for aws instances.
    cores = numCeil (numFloor (cpuCount / cfgNode.instances) 2) 8;

    # We don't use the mkTopology function directly from cardanoLib because that function
    # determines p2p usage based on network EnableP2P definition, whereas we wish to
    # determine p2p usage from individual node configuration
    mkTopology = env: let
      legacyTopology = mkEdgeTopology {
        edgeNodes = [env.relaysNew];
        valency = 2;
        edgePort = env.edgePort or 3001;
      };

      p2pTopology = mkEdgeTopologyP2P {
        inherit (env) edgeNodes useLedgerAfterSlot;
      };
    in
      if cfgNode ? useNewTopology
      then
        if (elem cfgNode.useNewTopology [null true])
        then p2pTopology
        else legacyTopology
      else p2pTopology;

    iRange = range 0 (cfgNode.instances - 1);
    isMithrilEnv = cfgMithril.enable && elem environmentName cfgMithril.allowedNetworks;
    isMithrilAncillary = cfgMithril.enable && elem environmentName cfgMithril.allowedAncillary;

    cfgNode = nixos.config.services.cardano-node;
    cfgMithril = nixos.config.services.mithril-client;
    cfgTracer = nixos.config.services.cardano-tracer;

    optNode = nixos.options.services.cardano-node;
  in {
    key = ./profile-cardano-node-group.nix;

    # Leave the import of the upstream cardano-node service for
    # cardano-parts consuming repos so that service import can be customized.
    #
    # Unfortunately, we can't customize the import based on
    # perNode nixos options as this leads to infinite recursion.
    #
    # imports = [
    #   nixos.config.cardano-parts.perNode.pkgs.cardano-node-service;
    # ];

    options = {
      services = {
        cardano-node = {
          shareNodeSocket = mkOption {
            type = bool;
            default = false;
            description = ''
              Makes the node socket for instance 0 only group writeable.
              Removes socket permissions for other users without changing permissions on other node files.
              This is done using an inotifywait service to avoid long systemd job startups using postStart.
            '';
          };

          totalCpuCount = mkOption {
            type = ints.positive;
            default = min cpuCount (2 * cfgNode.instances);
          };

          totalMaxHeapSizeMiB = mkOption {
            type = oneOf [ints.positive float];
            default = memMiB * 0.790;
          };
        };

        mithril-client = {
          enable = mkOption {
            type = bool;
            default = cfgNode.environments.${environmentName} ? mithrilAggregatorEndpointUrl;
            description = "Allow mithril-client to bootstrap cardano-node chain state.";
          };

          aggregatorEndpointUrl = mkOption {
            type = str;
            default = cfgNode.environments.${environmentName}.mithrilAggregatorEndpointUrl or "";
            description = "The mithril aggregator endpoint url.";
          };

          allowedAncillary = mkOption {
            type = listOf str;
            default = mithrilAllowedAncillaryNetworks;
            description = ''
              A list of cardano networks permitted to use mithril ancillary state.
            '';
          };

          allowedNetworks = mkOption {
            type = listOf str;
            default = mithrilAllowedNetworks;
            description = ''
              A list of cardano networks permitted to use mithril snapshots.
            '';
          };

          ancillaryVerificationKey = mkOption {
            type = str;
            default = cfgNode.environments.${environmentName}.mithrilAncillaryVerificationKey or "";
            description = "The mithril ancillary verification key.";
          };

          genesisVerificationKey = mkOption {
            type = str;
            default = cfgNode.environments.${environmentName}.mithrilGenesisVerificationKey or "";
            description = "The mithril genesis verification key.";
          };

          snapshotDigest = mkOption {
            type = str;
            default = "latest";
            description = "The mithril snapshot digest id or `latest` for the most recently taken snapshot.";
          };

          verifyingPools = mkOption {
            type = listOf str;
            default = mithrilVerifyingPools.${environmentName};
            description = ''
              A list of verifying pool id strings in bech32.

              If veryifySnapshotSignature boolean is true, the mithril snapshot will only be used if at least one
              of the listed pools has signed the snapshot.
            '';
          };

          verifySnapshotSignature = mkOption {
            type = bool;
            default = true;
            description = ''
              Only use a mithril snapshot if it is signed by at least one of the pools in the verifyingPools list
              for the respective environment.
            '';
          };
        };
      };
    };

    config = {
      environment.systemPackages =
        [
          config.cardano-parts.pkgs.bech32
          cardano-cli
          cardano-node
          config.cardano-parts.pkgs.db-analyser
          config.cardano-parts.pkgs.db-synthesizer
          config.cardano-parts.pkgs.db-truncater
          self'.packages.db-analyser-ng
          self'.packages.db-synthesizer-ng
          self'.packages.db-truncater-ng
          self'.packages.snapshot-converter
          self'.packages.snapshot-converter-ng
        ]
        ++ optional isMithrilEnv mithril-client-cli
        ++ optional (!cfgNode.useLegacyTracing) cardano-tracer;

      environment = {
        shellAliases = {
          cardano-reload-topology = ''
            pkill --echo --signal SIGHUP cardano-node \
              | sed 's/killed/signaled to reload p2p topology, check logs for "Performing topology configuration update"/g'
          '';

          cardano-show-kes-period = ''
            echo "Current KES period for environment ${environmentName}: $(($(cardano-cli latest query tip | jq .slot) / ${toString slotsPerKESPeriod}))"
          '';

          cardano-show-p2p-conns = ''
            pkill --echo --signal SIGUSR1 cardano-node \
              | sed 's/killed/signaled to dump p2p TrState info, check logs for details/g'
          '';
        };

        variables =
          {
            CARDANO_NODE_NETWORK_ID =
              if (environmentName == "mainnet")
              then "mainnet"
              else toString protocolMagic;
            CARDANO_NODE_SNAPSHOT_URL = mkIf (environmentName == "mainnet") "https://update-cardano-mainnet.iohk.io/cardano-node-state/db-mainnet.tar.gz";
            CARDANO_NODE_SNAPSHOT_SHA256_URL = mkIf (environmentName == "mainnet") "https://update-cardano-mainnet.iohk.io/cardano-node-state/db-mainnet.tar.gz.sha256sum";
            CARDANO_NODE_SOCKET_PATH = cfgNode.socketPath 0;
            TESTNET_MAGIC = toString protocolMagic;
          }
          // optionalAttrs isMithrilEnv {
            AGGREGATOR_ENDPOINT = cfgMithril.aggregatorEndpointUrl;
            GENESIS_VERIFICATION_KEY = cfgMithril.genesisVerificationKey;
          };
      };

      # Leave firewall rules to role config
      # networking.firewall = {allowedTCPPorts = [cardanoNodePort];};

      services = {
        cardano-node =
          {
            enable = true;
            environment = environmentName;

            # Setting environments to the perNode cardanoLib default ensures
            # that nodeConfig is obtained from perNode cardanoLib iohk-nix pin.
            environments = mkDefault cardanoLib.environments;

            package = mkDefault cardano-node;
            cardanoNodePackages = mkDefault cardano-node-pkgs;
            nodeId = mkDefault nodeId;

            # Time to move to the new tracing system as default!
            useLegacyTracing = mkDefault false;

            nodeConfig = mkForce (
              if cfgNode.useLegacyTracing
              then cardanoLib.environments.${environmentName}.nodeConfigLegacy
              else cardanoLib.environments.${environmentName}.nodeConfig
            );

            useSystemdReload = mkDefault true;

            topology = mkDefault (
              if
                (cfgNode.producers == [])
                && cfgNode.publicProducers == []
                && cfgNode.bootstrapPeers == null
                && (flatten (map cfgNode.instanceProducers iRange)) == []
                && (flatten (map cfgNode.instancePublicProducers iRange)) == []
              then mkTopology cardanoLib.environments.${environmentName}
              else null
            );

            # Once 10.6.0 becomes a full release and not only a pre-release, the if statement here can be simplified to only set the acceptAt case.
            tracerSocketPathConnect = mkIf (!cfgNode.useLegacyTracing) (
              if cfgTracer ? acceptAt
              then mkDefault cfgTracer.acceptAt
              else mkDefault cfgTracer.acceptingSocket
            );

            hostAddr = mkDefault hostAddr;

            # Node will start on ipv4 only machines with a binding to ::/0, but it
            # will also then consume resources unnecessarily by trying to bind to
            # other ipv6 peers.
            ipv6HostAddr = mkIf ((nixos.config.ips.publicIpv6 or "") != "") hostAddrIpv6;

            port = mkDefault cardanoNodePort;
            producers = mkDefault [];
            publicProducers = mkDefault [];

            extraNodeConfig =
              {
                # The maximum number of used peers when fetching newly forged blocks
                MaxConcurrencyDeadline = 4;
              }
              // optionalAttrs cfgNode.useLegacyTracing {
                UseTraceDispatcher = false;

                hasPrometheus = [cfgNode.hostAddr cardanoNodePrometheusExporterPort];

                # Use Journald output
                setupScribes = [
                  {
                    scKind = "JournalSK";
                    scName = "cardano";
                    scFormat = "ScText";
                  }
                ];

                defaultScribes = [["JournalSK" "cardano"]];
              }
              # Remove this optionalAttrs block once 10.6.0 is the latest full release
              // optionalAttrs (
                !(versionAtLeast cfgNode.nodeConfig.MinNodeVersion "10.6.0") && (isString cfgNode.operationalCertificate)
              ) {
                PeerSharing = false;
                TargetNumberOfKnownPeers = 100;
                TargetNumberOfRootPeers = 100;
              };

            extraNodeInstanceConfig = i:
              optionalAttrs (!cfgNode.useLegacyTracing) {
                TraceOptionNodeName =
                  if (i == 0)
                  then name
                  else "${name}-${toString i}";
              };

            extraServiceConfig = _: {
              # Allow up to 10 failures with 30 second restarts in a 15 minute window
              # before entering failure state and alerting
              startLimitBurst = 10;
              startLimitIntervalSec = 900;

              serviceConfig = {
                # The ~2.3% difference between M and MiB units is already included in the scaling factor
                MemoryMax = "${toString (1.15 * cfgNode.totalMaxHeapSizeMiB / cfgNode.instances)}M";
                LimitNOFILE = "65535";

                # Ensure quick restarts on any condition
                Restart = "always";
                RestartSec = 30;

                # Node uses SIGINT rather than the systemd default of SIGTERM for clean shutdown
                KillSignal = "SIGINT";
              };
            };

            # These RTS changes from nixos upstream defaults: `-N2`
            # improving chainsync speed when -N >= 4 and minimize blockperf measured
            # late delta_headers >= 10 seconds.  The primary factors in the late
            # delta_header reduction were observed to be:
            #   * -N >= 4 with a sufficiently sized machine
            #   * -M is sufficiently high. ex: ~13 -> 24 GiB on mainnet lowered late blocks significantly
            #
            # -qg1 -qb1 is adopted as recommended for newer GHC compiler usage:
            #
            #
            # Refs:
            #   https://github.com/IntersectMBO/cardano-node/pull/6222
            #   https://downloads.haskell.org/~ghc/latest/docs/html/users_guide/runtime_control.html
            rtsArgs = [
              # See the defn of cores above -- this will be constrained between 2 and 8, inclusive
              "-N${toString cores}"
              "-I0"
              "-A16m"
              "-qg1"
              "-qb1"
              "--disable-delayed-os-memory-return"
              "-M${toString (1.024 * cfgNode.totalMaxHeapSizeMiB / cfgNode.instances)}M"
            ];

            systemdSocketActivation = false;
          }
          // optionalAttrs (optNode ? useNewTopology) {
            # Fall back to the iohk-nix environment base topology definition if no custom producers are defined.
            # As of cardano-node version 10.6.0, useNewTopology is deprecated and will be removed upon Dijkstra hard fork.
            # Once 10.6.0 becomes a full release and not only a pre-release, the if statement here can be simplified to only set the null case.
            # Once ouroboros-network >= 0.22.2 is merged into node with 10.6.0, useNewTopology should be set to null.
            useNewTopology =
              if optNode.useNewTopology.type.description == "boolean"
              then mkDefault true
              # When ouroboros-network >= 0.22.2 is in use:
              else mkDefault null;
          };

        cardano-tracer = mkIf (nixos.config.services ? cardano-tracer && !cfgNode.useLegacyTracing) {
          enable = mkDefault true;
          environment = environmentName;
          package = mkDefault cardano-tracer;
          cardanoNodePackages = mkDefault cardano-node-pkgs;
          resourceFreq = mkDefault (60 * 1000);

          # Default the tracer to rotating files under logRoot instead of the
          # upstream JournalMode. cardano-node already logs to journald via its
          # default Stdout backend, so tracer JournalMode is mostly duplication -
          # and at high trace volume it rotates the journal every few minutes,
          # wedging journal followers like alloy's loki.source.journal
          # (grafana/loki#4053).
          logging = mkDefault [
            {
              logFormat = "ForMachine";
              logMode = "FileMode";
            }
          ];
        };
      };

      systemd.services = let
        serviceName = i:
          if cfgNode.instances == 1
          then "cardano-node"
          else "cardano-node-${toString i}";
      in
        {
          cardano-node-socket-share = mkIf cfgNode.shareNodeSocket {
            # Follow the node lifecycle without starting an intentionally
            # stopped node when this helper is started or retried.
            after = ["${serviceName 0}.service"];
            partOf = ["${serviceName 0}.service"];
            wantedBy = ["${serviceName 0}.service"];

            # Allow up to 10 failures with 30 second restarts in a 15 minute window
            # before entering failure state and alerting
            startLimitBurst = 10;
            startLimitIntervalSec = 900;

            serviceConfig = {
              # Skip rather than fail when activation starts this helper before
              # the node. The node's Upholds retries it once the node is active.
              ExecCondition = "${pkgs.systemd}/bin/systemctl is-active --quiet ${serviceName 0}.service";
              ExecStart = getExe (pkgs.writeShellApplication {
                name = "cardano-node-socket-share";
                runtimeInputs = with pkgs; [inotify-tools];
                text = ''
                  TARGET="${cfgNode.socketPath 0}"
                  NAME=$(basename "$TARGET")
                  DIR=$(dirname "$TARGET")

                  MK_SOCKET_WRITABLE() {
                    if [ -S "$TARGET" ]; then
                      # Restrict only the socket, preserving group access for consumers.
                      chmod g+w,o-rwx "$TARGET"
                      echo "Cardano-node socket file for instance 0 at $TARGET has been made group writeable with no access for other users"
                    fi
                  }

                  # For the case the socket already exists when this service starts
                  MK_SOCKET_WRITABLE

                  while inotifywait --include "$NAME" "$DIR"; do
                    MK_SOCKET_WRITABLE
                  done
                '';
              });

              Restart = "always";
              RestartSec = 30;
            };
          };
        }
        // foldl' (acc: i:
          recursiveUpdate acc {
            "${serviceName i}" = {
              # Recover a helper skipped by ExecCondition during activation.
              # This dependency runs from node to helper, so the helper cannot
              # start an intentionally stopped node. Only instance 0 shares its socket.
              unitConfig.Upholds = mkIf (cfgNode.shareNodeSocket && i == 0) "cardano-node-socket-share.service";

              # Ensure node can query from /etc/hosts properly if dnsmasq service is enabled
              after = mkIf nixos.config.services.dnsmasq.enable ["dnsmasq.service"];
              wants = mkIf nixos.config.services.dnsmasq.enable ["dnsmasq.service"];

              serviceConfig = {
                ExecStartPre = getExe (pkgs.writeShellApplication {
                  name = "cardano-node-pre-start";
                  runtimeInputs = with pkgs; [curl gnugrep gnutar jq gzip] ++ optional isMithrilEnv mithril-client-cli;
                  text = let
                    mithril-client-bootstrap = optionalString isMithrilEnv ''
                      if ! [ -d "$DB_DIR" ]; then
                        DIGEST="${cfgMithril.snapshotDigest}"

                        AGGREGATOR_ENDPOINT="${cfgMithril.aggregatorEndpointUrl}"
                        export AGGREGATOR_ENDPOINT

                        TMPSTATE="''${DB_DIR}-mithril"
                        rm -rf "$TMPSTATE"

                        # Prevent comparing two static strings in bash from causing a shellcheck failure
                        # shellcheck disable=SC2050
                        if [ "${boolToString cfgMithril.verifySnapshotSignature}" = "true" ]; then
                          if [ "$DIGEST" = "latest" ]; then
                            # If digest is "latest" search through all available recent snaps for signing verification.
                            SNAPSHOTS_JSON=$(mithril-client cardano-db snapshot list --json)
                            HASHES=$(jq -r '.[] | "\(.certificate_hash) \(.hash)"' <<< "$SNAPSHOTS_JSON")
                          else
                            # Otherwise, only attempt the specifically declared snapshot digest
                            SNAPSHOTS_JSON=$(mithril-client cardano-db snapshot show "$DIGEST" --json | jq -s)
                            HASHES=$(jq -r --arg DIGEST "$DIGEST" '.[] | select(.digest == $DIGEST) | "\(.certificate_hash) \(.hash)"' <<< "$SNAPSHOTS_JSON")
                          fi

                          SNAPSHOTS_COUNT=$(jq '. | length' <<< "$SNAPSHOTS_JSON")
                          VERIFYING_POOLS="${concatStringsSep "|" cfgMithril.verifyingPools}"
                          VERIFIED_SIGNED="false"
                          IDX=0

                          while read -r CERT_HASH DIGEST; do
                            ((IDX+=1))
                            RESPONSE=$(curl -s "$AGGREGATOR_ENDPOINT/certificate/$CERT_HASH")
                            SIGNERS=$(jq -r '.metadata.signers[] | .party_id' <<< "$RESPONSE")
                            if VERIFIED_BY=$(grep -E "$VERIFYING_POOLS" <<< "$SIGNERS"); then
                              VERIFIED_HASH="$CERT_HASH"
                              VERIFIED_DIGEST="$DIGEST"
                              VERIFIED_SEALED=$(jq -r '.metadata.sealed_at' <<< "$RESPONSE")
                              VERIFIED_SIGNED="true"
                              break
                            fi
                          done <<< "$HASHES"

                          if [ "$VERIFIED_SIGNED" = "true" ]; then
                            echo "The following mithril snapshot was signed by verifying pool(s):"
                            echo "Verified Digest: $VERIFIED_DIGEST"
                            echo "Verified Hash: $VERIFIED_HASH"
                            echo "Verified Sealed At: $VERIFIED_SEALED"
                            echo "Number of snapshots under review: $SNAPSHOTS_COUNT"
                            echo "Position index: $IDX"
                            echo "Verifying pools:"
                            echo "$VERIFIED_BY"
                            DIGEST="$VERIFIED_DIGEST"
                          else
                            echo "Of the $SNAPSHOTS_COUNT mithril snapshots examined, none were signed by any of the verifying pools:"
                            echo "$VERIFYING_POOLS" | tr '|' '\n'
                            echo "Mithril snapshot usage will be skipped."
                            exit 0
                          fi
                        fi

                        echo "Bootstrapping cardano-node-${toString i} state from mithril..."

                        # shellcheck disable=SC2050
                        if [ "${boolToString isMithrilAncillary}" = "true" ]; then
                          ANCILLARY_ARGS=("--include-ancillary" "--ancillary-verification-key" "${cfgMithril.ancillaryVerificationKey}")
                          echo "Bootstrapping using ancillary state..."
                        else
                          echo "Bootstrapping without ancillary state..."
                        fi

                        mithril-client --version
                        mithril-client \
                          -vvv \
                          cardano-db \
                          download \
                          "$DIGEST" \
                          --download-dir "$TMPSTATE" \
                          --genesis-verification-key "${cfgMithril.genesisVerificationKey}" \
                          ''${ANCILLARY_ARGS:+''${ANCILLARY_ARGS[@]}}
                        mv "$TMPSTATE/db" "$DB_DIR"
                        rm -rf "$TMPSTATE"
                        echo "Mithril bootstrap complete for $DB_DIR"
                      fi
                    '';
                  in ''
                    [ -n "''${DEBUG:-}" ] && set -x

                    # Node 11.3 checks the socket before the sharing helper can chmod it.
                    # Limit the default ACL to the runtime directory so DB files keep their modes.
                    if [[ -n "''${RUNTIME_DIRECTORY:-}" && "$RUNTIME_DIRECTORY" == ${lib.escapeShellArg (builtins.dirOf (cfgNode.socketPath i))} ]]; then
                      ${lib.getExe' pkgs.acl "setfacl"} -d -m u::rwx,g::r-x,o::--- "$RUNTIME_DIRECTORY"
                    fi

                    INSTANCE="${toString i}"
                    DB_DIR="${
                      if i == 0
                      then "db-${environmentName}"
                      else "db-${environmentName}-${toString i}"
                    }"
                    cd "$STATE_DIRECTORY"

                    # Legacy: if a db-restore.tar.gz file exists, use it to
                    # replace state of the first node instance.
                    if [ -f db-restore.tar.gz ] && [ "$INSTANCE" = "0" ]; then
                      echo "Restoring database from db-restore.tar.gz to $DB_DIR"
                      rm -rf "$DB_DIR"
                      tar xzf db-restore.tar.gz
                      rm db-restore.tar.gz
                    fi

                    # Mithril-client bootstrap code will follow if nixos option
                    # service.mithril-client.enable is true and the list of
                    # nixos option service.mithril-client.allowedNetworks
                    # includes this cardano configuration's network name.
                    ${mithril-client-bootstrap}
                  '';
                });

                # Allow long gunzip from db-restore or mithril restore, including on slow systems
                TimeoutStartSec = 8 * 3600;

                # Allow an extended stop period rather than have systemd kill
                # the node and result in a possibly extended replay on block
                # producers or high load relays.  The service can still be
                # killed manually before this time is reached if needed, ex:
                #   systemctl kill $SERVICE
                TimeoutStopSec = 600;
              };
            };
          }) {}
        iRange;

      users = {
        groups.cardano-node = {};
        users.cardano-node = {
          group = "cardano-node";
          isSystemUser = true;
        };
      };

      assertions = [
        {
          assertion = cpuCount >= 2 * cfgNode.instances;
          message = ''The CPU count on the machine "${name}" will be less 2 per cardano-node instance; performance may be degraded.'';
        }
      ];
    };
  });
}
