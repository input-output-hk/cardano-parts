# flakeModule: inputs.cardano-parts.flakeModules.pkgs
#
# TODO: Move this to a docs generator
#
# Attributes available on flakeModule import:
#   flake.cardano-parts.pkgs.special.cardanoLib
#   flake.cardano-parts.pkgs.special.cardanoLibCustom
#   flake.cardano-parts.pkgs.special.cardanoLibNg
#   flake.cardano-parts.pkgs.special.cardano-db-sync-schema
#   flake.cardano-parts.pkgs.special.cardano-db-sync-schema-ng
#   flake.cardano-parts.pkgs.special.cardano-db-sync-pkgs
#   flake.cardano-parts.pkgs.special.cardano-db-sync-pkgs-ng
#   flake.cardano-parts.pkgs.special.cardano-db-sync-service
#   flake.cardano-parts.pkgs.special.cardano-db-sync-service-ng
#   flake.cardano-parts.pkgs.special.cardano-faucet-service
#   flake.cardano-parts.pkgs.special.cardano-metadata-pkgs
#   flake.cardano-parts.pkgs.special.cardano-metadata-service
#   flake.cardano-parts.pkgs.special.cardano-node-pkgs
#   flake.cardano-parts.pkgs.special.cardano-node-pkgs-ng
#   flake.cardano-parts.pkgs.special.cardano-node-service
#   flake.cardano-parts.pkgs.special.cardano-node-service-ng
#   flake.cardano-parts.pkgs.special.cardano-ogmios-service
#   flake.cardano-parts.pkgs.special.cardano-smash-service
#   flake.cardano-parts.pkgs.special.cardano-smash-service-ng
#   flake.cardano-parts.pkgs.special.cardano-submit-api-service
#   flake.cardano-parts.pkgs.special.cardano-submit-api-service-ng
#   flake.cardano-parts.pkgs.special.cardano-tracer-service
#   flake.cardano-parts.pkgs.special.cardano-tracer-service-ng
#   perSystem.cardano-parts.pkgs.bech32
#   perSystem.cardano-parts.pkgs.blockperf
#   perSystem.cardano-parts.pkgs.cardano-address
#   perSystem.cardano-parts.pkgs.cardano-cli
#   perSystem.cardano-parts.pkgs.cardano-cli-ng
#   perSystem.cardano-parts.pkgs.cardano-db-sync
#   perSystem.cardano-parts.pkgs.cardano-db-sync-ng
#   perSystem.cardano-parts.pkgs.cardano-db-tool
#   perSystem.cardano-parts.pkgs.cardano-db-tool-ng
#   perSystem.cardano-parts.pkgs.cardano-faucet
#   perSystem.cardano-parts.pkgs.cardano-faucet-ng
#   perSystem.cardano-parts.pkgs.cardano-node
#   perSystem.cardano-parts.pkgs.cardano-node-ng
#   perSystem.cardano-parts.pkgs.cardano-ogmios
#   perSystem.cardano-parts.pkgs.cardano-signer
#   perSystem.cardano-parts.pkgs.cardano-smash
#   perSystem.cardano-parts.pkgs.cardano-smash-ng
#   perSystem.cardano-parts.pkgs.cardano-submit-api
#   perSystem.cardano-parts.pkgs.cardano-submit-api-ng
#   perSystem.cardano-parts.pkgs.cardano-testnet
#   perSystem.cardano-parts.pkgs.cardano-testnet-ng
#   perSystem.cardano-parts.pkgs.cardano-tracer
#   perSystem.cardano-parts.pkgs.cardano-wallet
#   perSystem.cardano-parts.pkgs.cc-sign
#   perSystem.cardano-parts.pkgs.colemena
#   perSystem.cardano-parts.pkgs.db-analyser
#   perSystem.cardano-parts.pkgs.db-synthesizer
#   perSystem.cardano-parts.pkgs.db-truncater
#   perSystem.cardano-parts.pkgs.metadata-server
#   perSystem.cardano-parts.pkgs.metadata-sync
#   perSystem.cardano-parts.pkgs.metadata-validator-github
#   perSystem.cardano-parts.pkgs.metadata-webhook
#   perSystem.cardano-parts.pkgs.mithril-client-cli
#   perSystem.cardano-parts.pkgs.mithril-client-cli-ng
#   perSystem.cardano-parts.pkgs.mithril-signer
#   perSystem.cardano-parts.pkgs.mithril-signer-ng
#   perSystem.cardano-parts.pkgs.orchestrator-cli
#   perSystem.cardano-parts.pkgs.snapshot-converter
#   perSystem.cardano-parts.pkgs.snapshot-converter-ng
#   perSystem.cardano-parts.pkgs.token-metadata-creator
#   perSystem.cardano-parts.pkgs.tx-bundle
#
# Tips:
#   * perSystem attrs are simply accessed through [config.]<...> from within system module context
#   * flake level attrs are accessed from flake at [config.]flake.cardano-parts.pkgs.<...>
{localFlake}: flake @ {
  flake-parts-lib,
  lib,
  withSystem,
  ...
}: let
  inherit (flake-parts-lib) mkPerSystemOption;
  inherit (lib) filterAttrs init last mdDoc mkOption updateManyAttrsByPath;
  inherit (lib.types) anything attrsOf functionTo package path str submodule;

  # Resolve the service and package from the same pin only when a downstream enables Ogmios.
  ogmiosFlake = builtins.getFlake "github:input-output-hk/cardano-ogmios/57525018e0ac8760311960091761bfcae8ef85b5";

  removeManyByPath = listofPathLists:
    updateManyAttrsByPath (map (
        pathList: {
          path = init pathList;
          update = filterAttrs (n: _: n != (last pathList));
        }
      )
      listofPathLists);

  mkCardanoLib = system: flakeRef:
  # If dead environments need to be filtered from iohk-nix, add them here
  # as list items of ["environments" "$DEAD_ENV_NAME"].
    removeManyByPath []
    (import localFlake.inputs.nixpkgs {
      inherit system;
      overlays = map (
        overlay: flakeRef.overlays.${overlay}
      ) (builtins.attrNames flakeRef.overlays);
    })
    .cardanoLib;

  mainSubmodule = submodule {
    options = {
      pkgs = mkOption {
        type = mainPkgsSubmodule;
        description = mdDoc "Cardano-parts packages options";
        default = {};
      };
    };
  };

  mainPkgsSubmodule = submodule {
    options = {
      special = mkOption {
        type = specialPkgsSubmodule;
        description = mdDoc "Cardano-parts special package options";
        default = {};
      };
    };
  };

  specialPkgsSubmodule = submodule {
    options = {
      cardanoLib = mkOption {
        type = anything;
        description = mdDoc ''
          The cardano-parts system dependent default package for cardanoLib.

          Iohk-nix cardanoLib is not a proper package derivation and
          fails flake .#packages.$system type checking. On the other hand,
          in .#legacyPackages.$system it is ignored but useable.

          Since cardanoLib is system dependent, placing it in
          legacyPackages seems most appropriate.

          The definition must be a function of system.
        '';
        default = system: mkCardanoLib system localFlake.inputs.iohk-nix;
      };

      cardanoLibCustom = mkOption {
        type = anything;
        description = mdDoc ''
          The cardano-parts system dependent default package for cardanoLibCustom.

          This is the same as the cardanoLib option with the exception that a
          custom iohk-nix flake input is passed as an arg to obtain cardanoLib.

          The definition must be a function of iohk-nix input and system.
        '';
        default = iohk-nix: system: mkCardanoLib system iohk-nix;
      };

      cardanoLibNg = mkOption {
        type = anything;
        description = mdDoc ''
          The cardano-parts system dependent default package for cardanoLibNg.

          This is the same as the cardanoLib option with the exception that the
          iohk-nix-ng flake input is used to obtain cardanoLib.

          The definition must be a function of system.
        '';
        default = system: mkCardanoLib system localFlake.inputs.iohk-nix-ng;
      };

      cardano-db-sync-pkgs = mkOption {
        type = functionTo (attrsOf anything);
        description = mdDoc ''
          The cardano-parts default cardano-db-sync-pkgs attrset.

          Used in cardano-db-sync nixos related services, such as smash and
          service schema.  This is an attrset of packages and not a proper
          package derivation.

          The definition must be a function of system.
        '';
        default = system: {
          cardanoDbSyncHaskellPackages.cardano-db-tool.components.exes.cardano-db-tool =
            withSystem system ({config, ...}: config.cardano-parts.pkgs.cardano-db-tool);
          cardanoLib = flake.config.flake.cardano-parts.pkgs.special.cardanoLib system;
          schema = flake.config.flake.cardano-parts.pkgs.special.cardano-db-sync-schema;
        };
      };

      cardano-db-sync-pkgs-ng = mkOption {
        type = functionTo (attrsOf anything);
        description = mdDoc ''
          The cardano-parts default cardano-db-sync-pkgs-ng attrset.

          This is the same as the cardano-db-sync-pkgs option with the exception that the
          *-ng flake inputs or packages are used for composing the package set.

          The definition must be a function of system.
        '';
        default = system: {
          cardanoDbSyncHaskellPackages.cardano-db-tool.components.exes.cardano-db-tool =
            withSystem system ({config, ...}: config.cardano-parts.pkgs.cardano-db-tool-ng);
          cardanoLib = flake.config.flake.cardano-parts.pkgs.special.cardanoLibNg system;
          schema = flake.config.flake.cardano-parts.pkgs.special.cardano-db-sync-schema-ng;
        };
      };

      cardano-db-sync-schema = mkOption {
        type = path;
        description = mdDoc ''
          The cardano-parts default cardano-db-sync-schema path.

          Used in cardano-db-sync to provide migration schema.
          Keep this schema pin aligned with the db-sync package.
        '';
        default = "${localFlake.inputs.cardano-db-sync-schema}/schema";
      };

      cardano-db-sync-schema-ng = mkOption {
        type = path;
        description = mdDoc ''
          The cardano-parts default cardano-db-sync-schema-ng path.

          This is the same as the cardano-db-sync-schema option with the exception that the
          *-ng flake inputs or packages are used for composing the option.
        '';
        default = "${localFlake.inputs.cardano-db-sync-schema-ng}/schema";
      };

      cardano-metadata-pkgs = mkOption {
        type = functionTo (attrsOf anything);
        description = mdDoc ''
          The cardano-parts default cardano-metadata-pkgs attrset.

          The definition must be a function of system.
        '';
        default = system: {
          metadata-server = withSystem system ({config, ...}: config.cardano-parts.pkgs.metadata-server);
          metadata-sync = withSystem system ({config, ...}: config.cardano-parts.pkgs.metadata-sync);
          metadata-validator-github = withSystem system ({config, ...}: config.cardano-parts.pkgs.metadata-validator-github);
          metadata-webhook = withSystem system ({config, ...}: config.cardano-parts.pkgs.metadata-webhook);
          token-metadata-creator = withSystem system ({config, ...}: config.cardano-parts.pkgs.token-metadata-creator);
        };
      };

      cardano-node-pkgs = mkOption {
        type = functionTo (attrsOf anything);
        description = mdDoc ''
          The cardano-parts default cardano-node-pkgs attrset.

          Used in cardano-node nixos service as an alternative to specifying
          packages individually.  This is an attrset of packages and not a proper
          package derivation.

          The definition must be a function of system.
        '';
        default = system: {
          cardano-cli = withSystem system ({config, ...}: config.cardano-parts.pkgs.cardano-cli);
          cardano-node = withSystem system ({config, ...}: config.cardano-parts.pkgs.cardano-node);
          cardano-submit-api = withSystem system ({config, ...}: config.cardano-parts.pkgs.cardano-submit-api);
          cardano-tracer = withSystem system ({config, ...}: config.cardano-parts.pkgs.cardano-tracer);
          cardanoLib = flake.config.flake.cardano-parts.pkgs.special.cardanoLib system;
        };
      };

      cardano-node-pkgs-ng = mkOption {
        type = functionTo (attrsOf anything);
        description = mdDoc ''
          The cardano-parts default cardano-node-pkgs-ng attrset.

          This is the same as the cardano-node-pkgs option with the exception that the
          *-ng flake inputs or packages are used for composing the package set.

          The definition must be a function of system.
        '';
        default = system: {
          cardano-cli = withSystem system ({config, ...}: config.cardano-parts.pkgs.cardano-cli-ng);
          cardano-node = withSystem system ({config, ...}: config.cardano-parts.pkgs.cardano-node-ng);
          cardano-submit-api = withSystem system ({config, ...}: config.cardano-parts.pkgs.cardano-submit-api-ng);
          cardano-tracer = withSystem system ({config, ...}: config.cardano-parts.pkgs.cardano-tracer-ng);
          cardanoLib = flake.config.flake.cardano-parts.pkgs.special.cardanoLibNg system;
        };
      };

      cardano-db-sync-service = mkOption {
        type = str;
        description = mdDoc "The cardano-parts default cardano-db-sync-service import path string.";
        default = "${localFlake.inputs.cardano-db-sync-service}/nix/nixos/cardano-db-sync-service.nix";
      };

      cardano-db-sync-service-ng = mkOption {
        type = str;
        description = mdDoc "The cardano-parts default cardano-db-sync-service-ng import path string.";
        default = "${localFlake.inputs.cardano-db-sync-service-ng}/nix/nixos/cardano-db-sync-service.nix";
      };

      # TODO: Module import fixup for local services
      cardano-faucet-service = mkOption {
        type = str;
        description = mdDoc "The cardano-parts default cardano-faucet-service import path string.";
        # default = localFlake.nixosModules.service-cardano-faucet;
        default = "${localFlake}/flake/nixosModules/service-cardano-faucet.nix";
      };

      cardano-metadata-service = mkOption {
        type = str;
        description = mdDoc "The cardano-parts default cardano-metadata-service import path string.";
        default = "${localFlake.inputs.cardano-metadata-service}/nix/nixos/default.nix";
      };

      cardano-node-service = mkOption {
        type = str;
        description = mdDoc "The cardano-parts default cardano-node-service import path string.";
        default = "${localFlake.inputs.cardano-node-service}/nix/nixos/cardano-node-service.nix";
      };

      cardano-node-service-ng = mkOption {
        type = str;
        description = mdDoc "The cardano-parts default cardano-node-service-ng import path string.";
        default = "${localFlake.inputs.cardano-node-service-ng}/nix/nixos/cardano-node-service.nix";
      };

      cardano-ogmios-service = mkOption {
        type = str;
        description = mdDoc "The cardano-parts default cardano-ogmios-service import path string.";
        # default = "${localFlake.inputs.cardano-ogmios-service}/nix/nixos";
        default = "${ogmiosFlake}/nix/nixos";
      };

      cardano-smash-service = mkOption {
        type = str;
        description = mdDoc "The cardano-parts default cardano-smash-service import path string.";
        default = "${localFlake.inputs.cardano-db-sync-service}/nix/nixos/smash-service.nix";
      };

      cardano-submit-api-service = mkOption {
        type = str;
        description = mdDoc "The cardano-parts default cardano-submit-api-service import path string.";
        default = "${localFlake.inputs.cardano-submit-api-service}/nix/nixos/cardano-submit-api-service.nix";
      };

      cardano-submit-api-service-ng = mkOption {
        type = str;
        description = mdDoc "The cardano-parts default cardano-submit-api-service-ng import path string.";
        default = "${localFlake.inputs.cardano-submit-api-service-ng}/nix/nixos/cardano-submit-api-service.nix";
      };

      cardano-tracer-service = mkOption {
        type = str;
        description = mdDoc "The cardano-parts default cardano-tracer-service import path string.";
        default = "${localFlake.inputs.cardano-tracer-service}/nix/nixos/cardano-tracer-service.nix";
      };

      cardano-tracer-service-ng = mkOption {
        type = str;
        description = mdDoc "The cardano-parts default cardano-tracer-service-ng import path string.";
        default = "${localFlake.inputs.cardano-tracer-service-ng}/nix/nixos/cardano-tracer-service.nix";
      };
    };
  };
in
  with lib; {
    options = {
      # Top level option definition
      flake.cardano-parts = mkOption {
        type = mainSubmodule;
      };

      perSystem = mkPerSystemOption ({
        config,
        pkgs,
        system,
        ...
      }: let
        cfg = config.cardano-parts;
        cfgPkgs = cfg.pkgs;
        # caPkgs = localFlake.inputs.capkgs.packages.${system};
        packagesFor = input: localFlake.inputs.${input}.packages.${system};

        mkPkg = name: pkg: {
          ${name} = mkOption {
            type = package;
            description = mdDoc "The cardano-parts default package for ${name}.";
            default = pkg;
          };
        };

        mkWrapper = name: pkg: let
          pkgName = pkg.meta.mainProgram or (getName pkg);
        in
          with pkgs;
            runCommand name
            {
              allowSubstitutes = false;
              executable = true;
              preferLocalBuild = true;

              text = ''
                #!${runtimeShell}
                exec ${getExe pkg} "$@"
              '';

              checkPhase = ''
                ${stdenv.shellDryRun} "$target"
              '';

              passAsFile = ["text"];

              meta = {
                description = "Wrapper for ${getName pkg}${
                  if getVersion pkg != ""
                  then " (${getVersion pkg})"
                  else ""
                }";
                mainProgram = name;
              };
              version = getVersion pkg;
            }
            ''
              target=$out${lib.escapeShellArg "/bin/${name}"}
              mkdir -p "$(dirname "$target")"

              if [ -e "$textPath" ]; then
                mv "$textPath" "$target"
              else
                echo -n "$text" > "$target"
              fi

              if [ -n "$executable" ]; then
                chmod +x "$target"
              fi

              # Preserve nixos bash and zsh command completions for the wrapped program
              if [ -d "${pkg}/share" ]; then
                cp -r "${pkg}/share" $out
                chmod -R +w $out/share
                ${getExe fd} --type f ${pkgName} $out/share --exec bash -c '
                  ${getExe gnused} -i "/\(COMPREPLY=\|completions=\)/ s#${pkgName}#${getExe pkg}#g" {}
                  ${getExe gnused} -i "/\(COMPREPLY=\|completions=\)/! s#${pkgName}#${pkgName}-ng#g" {}
                  mv {} {}-ng
                '
              fi

              eval "$checkPhase"
            '';

        mainPerSystemSubmodule = submodule {
          options = {
            pkgs = mkOption {
              type = pkgsSubmodule;
              description = mdDoc "Cardano-parts packages options";
              default = {};
            };
          };
        };

        pkgsSubmodule = let
          # Restore these bindings and the matching options below with the capkgs input and caPkgs.
          /*
          inherit (localFlake.inputs.blockperf.packages.x86_64-linux) blockperf;
          # blockperf = caPkgs.blockperf-johnalotoski-blockperf-main-2a6068d;

          credential-manager-release = "IntersectMBO-credential-manager-0-1-5-0-ba221bd";
          dbsync-release = "input-output-hk-cardano-db-sync-13-9-0-0-c49b726";
          dbsync-pre-release = "input-output-hk-cardano-db-sync-13-9-0-0-c49b726";

          # faucet = caPkgs."\"cardano-faucet:exe:cardano-faucet\"-input-output-hk-cardano-faucet-11-0a-829b8de";
          faucet = localFlake.inputs.cardano-faucet.packages.x86_64-linux."cardano-faucet:exe:cardano-faucet";

          # faucet-ng = caPkgs."\"cardano-faucet:exe:cardano-faucet\"-input-output-hk-cardano-faucet-leios-prototype-w40a-627b212";
          faucet-ng = localFlake.inputs.cardano-faucet-leios.packages.x86_64-linux."cardano-faucet:exe:cardano-faucet";

          metadata-pkg = pkg: caPkgs."${pkg}-input-output-hk-offchain-metadata-tools-v0-5-0-0-91eba72";
          # metadata-pkg = pkg: localFlake.inputs.cardano-metadata-service.packages.${system}.${pkg};

          mithril-release = "input-output-hk-mithril-2642-0-e85df3d";
          mithril-pre-release = "input-output-hk-mithril-unstable-9a5abbb";

          node-release = pkg: caPkgs."${pkg}-input-output-hk-cardano-node-11-1-3-938cba9";
          # node-release = pkg: localFlake.inputs.cardano-node-11-1-3.packages.x86_64-linux.${pkg};

          # node-pre-release = pkg: caPkgs."${pkg}-input-output-hk-cardano-node-11-2-3-2d0649f";
          node-pre-release = pkg: localFlake.inputs.cardano-node-11-2-4.packages.x86_64-linux.${pkg};
          */
          # Temporary pins from capkgs 2fc539d. Use each upstream's own lock
          # so its dependency graph stays out of downstream lockfiles.
          upstream = ref: (builtins.getFlake ref).packages.${system};
          addresses = upstream "github:IntersectMBO/cardano-addresses/b7387a1395e23e96f41ce07828e8a0ee32279bfb"; # 4.2.0
          census = upstream "github:input-output-hk/cardano-census/14fdac6050e2b0ce9926baaa9c2780ef7c46018e";
          dbsync = upstream "github:IntersectMBO/cardano-db-sync/6658252301aa9472f3d7a0ca32e0b66654b54089"; # 13.9.0.1
          dbsync-ng = upstream "github:IntersectMBO/cardano-db-sync/6f455ba9f7bad6037702cf45771bc758376c26e9"; # preview-12
          node-release = upstream "github:IntersectMBO/cardano-node/206291115de9cc2c6661827e60748468062f421b"; # 11.2.4
          node-pre-release = upstream "github:IntersectMBO/cardano-node/3d11801b2dbec354dfcd66943981f553a6b0093b"; # 12.0.1
          signer = upstream "github:johnalotoski/cardano-signer/4108dd34b71b98e853a9aa1c2eb7403a74b39929";
          wallet = upstream "github:cardano-foundation/cardano-wallet/b13cf08f7c8c3e59c408eaaf4307a71972e00e66";
          credentials = upstream "github:IntersectMBO/credential-manager/ba221bd081bb3f3377ed86c14db800fc6ebb7d9b";
          mithril = upstream "github:input-output-hk/mithril/bf2724d8e4f000b01814c84dbceb0ab25dca714c"; # 2650.0
          mithril-ng = upstream "github:input-output-hk/mithril/bfea0f420bda76043b80daf202757953d684e32d"; # 2652.0-preview
          metadata = upstream "github:input-output-hk/offchain-metadata-tools/91eba72d6e5e3b17cd49f625c9546f2c82df5a65";

          inherit (packagesFor "blockperf") blockperf;
          faucet = (packagesFor "cardano-faucet")."cardano-faucet:exe:cardano-faucet";
          faucet-ng = (packagesFor "cardano-faucet-leios")."cardano-faucet:exe:cardano-faucet";
        in
          submodule {
            # Original capkgs options
            /*
            options = foldl' recursiveUpdate {} [
              (mkPkg "bech32" (node-release "bech32"))
              (mkPkg "blockperf" blockperf)
              (mkPkg "cardano-address" caPkgs."\"cardano-addresses:exe:cardano-address\"-IntersectMBO-cardano-addresses-4-0-2-5c00d7b")
              (mkPkg "cardano-census" caPkgs.cardano-census-input-output-hk-cardano-census-main-14fdac6)
              (mkPkg "cardano-cli" ((node-release "cardano-cli") // {version = "11.2.3.0";}))
              (mkPkg "cardano-cli-ng" ((node-pre-release "cardano-cli") // {version = "11.7.0.0";}))
              (mkPkg "cardano-db-sync" caPkgs."\"cardano-db-sync:exe:cardano-db-sync\"-${dbsync-release}")
              (mkPkg "cardano-db-sync-ng" caPkgs."\"cardano-db-sync:exe:cardano-db-sync\"-${dbsync-pre-release}")
              (mkPkg "cardano-db-tool" caPkgs."\"cardano-db-tool:exe:cardano-db-tool\"-${dbsync-release}")
              (mkPkg "cardano-db-tool-ng" caPkgs."\"cardano-db-tool:exe:cardano-db-tool\"-${dbsync-pre-release}")
              (mkPkg "cardano-faucet" faucet)
              (mkPkg "cardano-faucet-ng" faucet-ng)
              (mkPkg "cardano-node" ((node-release "cardano-node") // {version = "11.1.3";}))
              (mkPkg "cardano-node-ng" ((node-pre-release "cardano-node") // {version = "11.2.4";}))
              (mkPkg "cardano-ogmios" caPkgs.ogmios-input-output-hk-cardano-ogmios-v6-14-0-5752501)
              (mkPkg "cardano-signer" caPkgs.cardano-signer-johnalotoski-cardano-signer-v1-34-0-4108dd3)
              (mkPkg "cardano-smash" caPkgs."cardano-smash-server-no-basic-auth-${dbsync-release}")
              (mkPkg "cardano-smash-ng" caPkgs."cardano-smash-server-no-basic-auth-${dbsync-pre-release}")
              (mkPkg "cardano-submit-api" (node-release "cardano-submit-api"))
              (mkPkg "cardano-submit-api-ng" (node-pre-release "cardano-submit-api"))
              (mkPkg "cardano-testnet" (node-release "cardano-testnet"))
              (mkPkg "cardano-testnet-ng" (node-pre-release "cardano-testnet"))
              (mkPkg "cardano-tracer" (node-release "cardano-tracer"))
              (mkPkg "cardano-tracer-ng" (node-pre-release "cardano-tracer"))
              (mkPkg "cardano-wallet" caPkgs.cardano-wallet-cardano-foundation-cardano-wallet-v2025-12-15-b13cf08)
              (mkPkg "cc-sign" caPkgs."cc-sign-${credential-manager-release}")
              (mkPkg "colmena" localFlake.inputs.colmena.packages.${system}.colmena)
              (mkPkg "db-analyser" (node-release "db-analyser"))
              (mkPkg "db-analyser-ng" (node-pre-release "db-analyser"))
              (mkPkg "db-synthesizer" (node-release "db-synthesizer"))
              (mkPkg "db-synthesizer-ng" (node-pre-release "db-synthesizer"))
              (mkPkg "db-truncater" (node-release "db-truncater"))
              (mkPkg "db-truncater-ng" (node-pre-release "db-truncater"))
              (mkPkg "isd" caPkgs.isd-isd-project-isd-v0-6-1-a4a5099)
              (mkPkg "process-compose" caPkgs.process-compose-F1bonacc1-process-compose-v1-90-0-50c81a8)
              (mkPkg "metadata-server" (metadata-pkg "metadata-server"))
              (mkPkg "metadata-sync" (metadata-pkg "metadata-sync"))
              (mkPkg "metadata-validator-github" (metadata-pkg "metadata-validator-github"))
              (mkPkg "metadata-webhook" (metadata-pkg "metadata-webhook"))
              (mkPkg "mithril-client-cli" (recursiveUpdate caPkgs."mithril-client-cli-${mithril-release}" {meta.mainProgram = "mithril-client";}))
              (mkPkg "mithril-client-cli-ng" (recursiveUpdate caPkgs."mithril-client-cli-${mithril-pre-release}" {meta.mainProgram = "mithril-client";}))
              (mkPkg "mithril-signer" (recursiveUpdate caPkgs."mithril-signer-${mithril-release}" {meta.mainProgram = "mithril-signer";}))
              (mkPkg "mithril-signer-ng" (recursiveUpdate caPkgs."mithril-signer-${mithril-pre-release}" {meta.mainProgram = "mithril-signer";}))
              (mkPkg "orchestrator-cli" caPkgs."orchestrator-cli-${credential-manager-release}")
              (mkPkg "snapshot-converter" (node-release "snapshot-converter"))
              (mkPkg "snapshot-converter-ng" (node-pre-release "snapshot-converter"))
              (mkPkg "token-metadata-creator" (recursiveUpdate (metadata-pkg "token-metadata-creator") {meta.mainProgram = "token-metadata-creator";}))
              (mkPkg "tx-bundle" caPkgs."tx-bundle-${credential-manager-release}")
            ];
            */

            # Temporary upstream and nixpkgs options
            options = foldl' recursiveUpdate {} [
              (mkPkg "bech32" node-release.bech32)
              (mkPkg "blockperf" blockperf)
              (mkPkg "cardano-address" addresses.cardano-address)
              (mkPkg "cardano-census" census.cardano-census)
              (mkPkg "cardano-cli" (node-release.cardano-cli // {version = "11.7.0.0";}))
              (mkPkg "cardano-cli-ng" (node-pre-release.cardano-cli // {version = "12.0.0.0";}))
              (mkPkg "cardano-db-sync" dbsync."cardano-db-sync:exe:cardano-db-sync")
              (mkPkg "cardano-db-sync-ng" dbsync-ng."cardano-db-sync:exe:cardano-db-sync")
              (mkPkg "cardano-db-tool" dbsync."cardano-db-tool:exe:cardano-db-tool")
              (mkPkg "cardano-db-tool-ng" dbsync-ng."cardano-db-tool:exe:cardano-db-tool")
              (mkPkg "cardano-faucet" faucet)
              (mkPkg "cardano-faucet-ng" faucet-ng)
              (mkPkg "cardano-node" (node-release.cardano-node // {version = "11.2.4";}))
              (mkPkg "cardano-node-ng" (node-pre-release.cardano-node // {version = "12.0.0";}))
              (mkPkg "cardano-ogmios" ogmiosFlake.packages.${system}.ogmios)
              (mkPkg "cardano-signer" signer.cardano-signer)
              (mkPkg "cardano-smash" dbsync.cardano-smash-server-no-basic-auth)
              (mkPkg "cardano-smash-ng" dbsync-ng.cardano-smash-server-no-basic-auth)
              (mkPkg "cardano-submit-api" node-release.cardano-submit-api)
              (mkPkg "cardano-submit-api-ng" node-pre-release.cardano-submit-api)
              (mkPkg "cardano-testnet" node-release.cardano-testnet)
              (mkPkg "cardano-testnet-ng" node-pre-release.cardano-testnet)
              (mkPkg "cardano-tracer" node-release.cardano-tracer)
              (mkPkg "cardano-tracer-ng" node-pre-release.cardano-tracer)
              (mkPkg "cardano-wallet" wallet.cardano-wallet)
              (mkPkg "cc-sign" credentials.cc-sign)
              (mkPkg "colmena" localFlake.inputs.colmena.packages.${system}.colmena)
              (mkPkg "db-analyser" node-release.db-analyser)
              (mkPkg "db-analyser-ng" node-pre-release.db-analyser)
              (mkPkg "db-synthesizer" node-release.db-synthesizer)
              (mkPkg "db-synthesizer-ng" node-pre-release.db-synthesizer)
              (mkPkg "db-truncater" node-release.db-truncater)
              (mkPkg "db-truncater-ng" node-pre-release.db-truncater)
              (mkPkg "isd" pkgs.isd)
              (mkPkg "process-compose" pkgs.process-compose)
              (mkPkg "metadata-server" metadata.metadata-server)
              (mkPkg "metadata-sync" metadata.metadata-sync)
              (mkPkg "metadata-validator-github" metadata.metadata-validator-github)
              (mkPkg "metadata-webhook" metadata.metadata-webhook)
              (mkPkg "mithril-client-cli" (recursiveUpdate mithril.mithril-client-cli {meta.mainProgram = "mithril-client";}))
              (mkPkg "mithril-client-cli-ng" (recursiveUpdate mithril-ng.mithril-client-cli {meta.mainProgram = "mithril-client";}))
              (mkPkg "mithril-signer" (recursiveUpdate mithril.mithril-signer {meta.mainProgram = "mithril-signer";}))
              (mkPkg "mithril-signer-ng" (recursiveUpdate mithril-ng.mithril-signer {meta.mainProgram = "mithril-signer";}))
              (mkPkg "orchestrator-cli" credentials.orchestrator-cli)
              (mkPkg "snapshot-converter" node-release.snapshot-converter)
              (mkPkg "snapshot-converter-ng" node-pre-release.snapshot-converter)
              (mkPkg "token-metadata-creator" (recursiveUpdate metadata.token-metadata-creator {meta.mainProgram = "token-metadata-creator";}))
              (mkPkg "tx-bundle" credentials.tx-bundle)
            ];
          };
      in {
        # perSystem level option definition
        options.cardano-parts = mkOption {
          type = mainPerSystemSubmodule;
        };

        # perSystem level config definition
        config = {
          cardano-parts = mkDefault {};

          packages = {
            # Keep Ogmios and Wallet available as lazy module options while
            # temporarily omitting them from flake packages and Hydra jobs.
            inherit
              (cfgPkgs)
              bech32
              blockperf
              cc-sign
              cardano-address
              cardano-census
              cardano-cli
              cardano-db-sync
              cardano-db-tool
              cardano-faucet
              cardano-node
              # cardano-ogmios
              cardano-signer
              cardano-smash
              cardano-submit-api
              cardano-testnet
              cardano-tracer
              # cardano-wallet
              colmena
              db-analyser
              db-synthesizer
              db-truncater
              process-compose
              isd
              metadata-server
              metadata-sync
              metadata-validator-github
              metadata-webhook
              mithril-client-cli
              mithril-signer
              orchestrator-cli
              snapshot-converter
              token-metadata-creator
              tx-bundle
              ;

            # The `-ng` variants provide wrapped derivations to avoid cli collision with their non-wrapped, non-ng counterparts.
            cardano-cli-ng = mkWrapper "cardano-cli-ng" cfgPkgs.cardano-cli-ng;
            cardano-db-sync-ng = mkWrapper "cardano-db-sync-ng" cfgPkgs.cardano-db-sync-ng;
            cardano-db-tool-ng = mkWrapper "cardano-db-tool-ng" cfgPkgs.cardano-db-tool-ng;
            cardano-faucet-ng = mkWrapper "cardano-faucet-ng" cfgPkgs.cardano-faucet-ng;
            cardano-node-ng = mkWrapper "cardano-node-ng" cfgPkgs.cardano-node-ng;
            cardano-smash-ng = mkWrapper "cardano-smash-ng" cfgPkgs.cardano-smash-ng;
            cardano-submit-api-ng = mkWrapper "cardano-submit-api-ng" cfgPkgs.cardano-submit-api-ng;
            cardano-testnet-ng = mkWrapper "cardano-testnet-ng" cfgPkgs.cardano-testnet-ng;
            cardano-tracer-ng = mkWrapper "cardano-tracer-ng" cfgPkgs.cardano-tracer-ng;
            db-analyser-ng = mkWrapper "db-analyser-ng" cfgPkgs.db-analyser-ng;
            db-synthesizer-ng = mkWrapper "db-synthesizer-ng" cfgPkgs.db-synthesizer-ng;
            db-truncater-ng = mkWrapper "db-truncater-ng" cfgPkgs.db-truncater-ng;
            mithril-client-cli-ng = mkWrapper "mithril-client-ng" cfgPkgs.mithril-client-cli-ng;
            mithril-signer-ng = mkWrapper "mithril-signer-ng" cfgPkgs.mithril-signer-ng;
            snapshot-converter-ng = mkWrapper "snapshot-converter-ng" cfgPkgs.snapshot-converter-ng;
          };
        };
      });
    };

    config = {
      # Top level config definition
      flake.cardano-parts = mkDefault {};

      flake.legacyPackages = foldl' (legacyPackages: system:
        recursiveUpdate
        legacyPackages {
          ${system}.cardanoLib = flake.config.flake.cardano-parts.pkgs.special.cardanoLib system;
        }) {}
      flake.config.systems;
    };
  }
