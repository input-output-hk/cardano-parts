# nixosModule: module-varnish
#
# TODO: Move this to a docs generator
#
# Attributes available on nixos module import:
#   config.services.varnish.<...>
#
# Tips:
#   * NixOS 26.11 removed varnish, including its nixos module, vmods and
#     prometheus exporter, in favor of vinyl-cache.
#   * This module provides them from the last pinned NixOS 26.05 release until
#     migration to vinyl-cache. Only machines importing this module are affected.
#   * The pin receives no updates. Varnish 8.0 is EOL, so any security fix needs
#     to be handled here. Remove this module after migration, along with the
#     nixpkgs-2605 flake input if nothing else uses it.
{inputs, ...}: {
  flake.nixosModules.module-varnish = {
    key = ./module-varnish.nix;

    imports = ["${inputs.nixpkgs-2605}/nixos/modules/services/web-servers/varnish"];

    nixpkgs.overlays = [
      (_: prev: {
        inherit
          (inputs.nixpkgs-2605.legacyPackages.${prev.stdenv.hostPlatform.system})
          prometheus-varnish-exporter
          varnish
          varnishPackages
          ;
      })
    ];
  };
}
