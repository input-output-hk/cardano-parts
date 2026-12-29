# flakeModule: inputs.cardano-parts.flakeModules.lib
#
# TODO: Move this to a docs generator
#
# Attributes available on flakeModule import:
#   flake.cardano-parts.lib.environmentDefaults
#   flake.cardano-parts.lib.opsLib
#   flake.cardano-parts.lib.topologyLib
#
# Tips:
#   * flake level attrs are accessed from flake level at [config.]flake.cardano-parts.lib.<...>
{lib, ...}: let
  inherit (lib) mdDoc mkDefault mkOption types;
  inherit (types) attrsOf anything functionTo submodule;

  mainSubmodule = submodule {
    options = {
      lib = mkOption {
        type = libSubmodule;
        description = mdDoc "Cardano-parts lib options";
        default = {};
      };
    };
  };

  networkDefaults = submodule {
    options =
      {
        magic = mkOption {
          type = types.ints.u32;
          description = mdDoc "Network magic used by local Cardano tools.";
        };
      }
      // lib.genAttrs ["UNSTABLE" "UNSTABLE_LIB" "UNSTABLE_MITHRIL" "UNSTABLE_DBSYNC"] (name:
        mkOption {
          type = types.bool;
          description = mdDoc "Default value of ``${name}`` for this network.";
        });
  };

  libSubmodule = submodule {
    options = {
      # Local tooling only. Colmena deployment pins are independent.
      environmentDefaults = mkOption {
        type = attrsOf networkDefaults;
        readOnly = true;
        description = mdDoc "Supported local networks, network magics and tool defaults for recipes, jobs and process-compose.";
        default = let
          stable = {
            UNSTABLE = false;
            UNSTABLE_LIB = false;
            UNSTABLE_MITHRIL = false;
            UNSTABLE_DBSYNC = false;
          };
          next = builtins.mapAttrs (_: _: true) stable;
        in {
          mainnet = stable // {magic = 764824073;};
          preprod = stable // {magic = 1;};
          preview =
            next
            // {
              magic = 2;
              UNSTABLE_MITHRIL = false;
            };
          dijkstra = stable // {magic = 6;};
          leios =
            stable
            // {
              magic = 164;
              UNSTABLE_LIB = true;
            };
          demo = next // {magic = 42;};
        };
      };

      opsLib = mkOption {
        type = functionTo (attrsOf anything);
        description = mdDoc ''
          The cardano-parts ops library.

          A miscellaneous library for shared code used in various places
          such as jobs, entrypoints and other ops related code.

          Consumers of the default definition of this library
          need to pass pkgs to initialize this library.
        '';
        default = import ./lib/ops.nix;
      };

      topologyLib = mkOption {
        type = functionTo (attrsOf anything);
        description = mdDoc ''
          The cardano-parts topology library.

          Consumers of the default definition of this library
          need to pass a valid cardano-parts.cluster.groups.$GROUPNAME
          to initialize this library for use in a given customizable
          cardano environment.
        '';
        default = import ./lib/topology.nix lib;
      };
    };
  };
in {
  options = {
    # Top level option definition
    flake.cardano-parts = mkOption {
      type = mainSubmodule;
    };
  };

  config = {
    # Top level config definition
    flake.cardano-parts = mkDefault {};
  };
}
