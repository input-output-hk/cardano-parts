{
  description = "Cardano Parts: nix flake parts for cardano clusters";

  inputs = {
    auth-keys-hub = {
      url = "github:input-output-hk/auth-keys-hub";
      inputs = {
        nixpkgs.follows = "nixpkgs";
        flake-parts.follows = "flake-parts";
        treefmt-nix.follows = "treefmt-nix";
      };
    };

    colmena = {
      url = "github:nix-community/colmena/v0.5.0";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    flake-parts.url = "github:hercules-ci/flake-parts";

    inputs-check = {
      url = "github:input-output-hk/inputs-check";
      inputs = {
        nixpkgs.follows = "nixpkgs";
        flake-parts.follows = "flake-parts";
      };
    };

    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.11";
    nix.url = "github:nixos/nix/2.36-maintenance";

    # Last NixOS 26.05 pin, only for packages removed or broken in 26.11:
    #   * varnish: see flake/nixosModules/module-varnish.nix
    #   * trafficserver: see flake/nixosModules/profile-mithril-relay.nix
    # Packages used from here receive no updates; remove once migrated.
    nixpkgs-2605.url = "github:nixos/nixpkgs/cd4ea8d57de16f4810bc5f14207bac45fbf19f67";

    opentofu-registry = {
      url = "github:opentofu/registry";
      flake = false;
    };

    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    terranix = {
      url = "github:terranix/terranix";
      inputs = {
        nixpkgs.follows = "nixpkgs";
        flake-parts.follows = "flake-parts";
      };
    };

    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Process compose related
    process-compose-flake.url = "github:Platonic-systems/process-compose-flake";
    services-flake.url = "github:juspay/services-flake/0.5.0";

    # Cardano related inputs
    # capkgs.url = "github:input-output-hk/capkgs";

    # Works with leios prototype version w49a
    iohk-nix.url = "github:input-output-hk/iohk-nix";

    # Works with leios prototype version w51a and 12.0.0
    iohk-nix-ng.url = "github:input-output-hk/iohk-nix";

    # For tmp local testing pins
    cardano-faucet.url = "github:input-output-hk/cardano-faucet";
    # Restore a separate URL when the Leios faucet diverges.
    cardano-faucet-leios.follows = "cardano-faucet";
    blockperf.url = "github:johnalotoski/blockperf";

    # Cardano-db-sync schema input pins, which must match the
    # versioning of the release and pre-release (-ng) dbsync
    # definitions found in flakeModule/pkgs.nix.
    cardano-db-sync-schema = {
      url = "github:IntersectMBO/cardano-db-sync?ref=refs/tags/13.9.0.1";
      flake = false;
    };

    cardano-db-sync-schema-ng = {
      url = "github:IntersectMBO/cardano-db-sync?ref=refs/tags/preview-12";
      flake = false;
    };

    # Cardano inputs required for nixos services follow. These services
    # are assigned to the flake.cardano-parts.pkgs.special.*-service
    # flakeModule options and do not necessarily reflect the software
    # versions running on those nixos services.
    cardano-census-service = {
      url = "github:input-output-hk/cardano-census";
      flake = false;
    };

    cardano-db-sync-service = {
      url = "github:IntersectMBO/cardano-db-sync?ref=refs/tags/13.9.0.1";
      flake = false;
    };

    cardano-db-sync-service-ng = {
      url = "github:IntersectMBO/cardano-db-sync?ref=refs/tags/preview-12";
      flake = false;
    };

    cardano-node-service = {
      url = "github:IntersectMBO/cardano-node/11.2.4";
      flake = false;
    };

    cardano-node-service-ng = {
      url = "github:IntersectMBO/cardano-node?ref=refs/tags/12.0.1";
      flake = false;
    };

    cardano-metadata-service = {
      url = "github:input-output-hk/offchain-metadata-tools?ref=refs/tags/v0.5.0.0";
      flake = false;
    };

    # cardano-ogmios-service = {
    #   url = "github:input-output-hk/cardano-ogmios/v6.14.0";
    #   flake = false;
    # };

    cardano-submit-api-service = {
      url = "github:IntersectMBO/cardano-node/11.2.4";
      flake = false;
    };

    cardano-submit-api-service-ng = {
      url = "github:IntersectMBO/cardano-node?ref=refs/tags/12.0.1";
      flake = false;
    };

    cardano-tracer-service = {
      url = "github:IntersectMBO/cardano-node/11.2.4";
      flake = false;
    };

    cardano-tracer-service-ng = {
      url = "github:IntersectMBO/cardano-node?ref=refs/tags/12.0.1";
      flake = false;
    };

    # cardano-wallet-service = {
    #   url = "github:cardano-foundation/cardano-wallet/v2025-12-15";
    #   flake = false;
    # };
  };

  outputs = inputs: let
    inherit ((import ./flake/lib.nix {inherit inputs;}).flake.lib) recursiveImports;
  in
    inputs.flake-parts.lib.mkFlake {inherit inputs;} ({
      flake-parts-lib,
      self,
      ...
    }: let
      inherit (flake-parts-lib) importApply;

      passLocalFlake = flakeModuleFile: extraCfg:
        importApply flakeModuleFile ({
            localFlake = self;
          }
          // extraCfg);

      fmAws = ./flakeModules/aws.nix;
      fmCluster = ./flakeModules/cluster.nix;
      fmEntrypoints = ./flakeModules/entrypoints.nix;
      fmJobs = passLocalFlake ./flakeModules/jobs.nix {};
      fmLib = ./flakeModules/lib.nix;
      fmPkgs = passLocalFlake ./flakeModules/pkgs.nix {};
      fmProcessCompose = passLocalFlake ./flakeModules/process-compose.nix {};
      fmShell = passLocalFlake ./flakeModules/shell.nix {};
    in {
      imports =
        recursiveImports [./flake ./perSystem]
        # Special imports
        ++ [
          fmAws
          fmCluster
          fmEntrypoints
          fmJobs
          fmLib
          fmPkgs
          fmShell
          inputs.inputs-check.flakeModule
          inputs.process-compose-flake.flakeModule
        ];

      systems = ["x86_64-linux"];

      flake = {
        flakeModules = {
          aws = fmAws;
          cluster = fmCluster;
          entrypoints = fmEntrypoints;
          jobs = fmJobs;
          lib = fmLib;
          pkgs = fmPkgs;
          process-compose = fmProcessCompose;
          shell = fmShell;
        };
      };

      debug = true;
    });

  nixConfig = {
    extra-substituters = ["https://cache.iog.io"];
    extra-trusted-public-keys = ["cache.iog.io:WRJe6Seo/cztEAe2f1vTQw26eX+7A37tnps9jdUsgJA="];
    allow-import-from-derivation = "true";
  };
}
