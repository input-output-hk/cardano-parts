{
  inputs,
  config,
  ...
}: {
  perSystem = {system, ...}: let
    inherit (import ../../flake.nix) nixConfig;
  in {
    # The virtiofs virtualisation seems to require >= 1M nofile hard limit to build successfully.
    packages.ami =
      (inputs.nixpkgs.lib.nixosSystem {
        modules = [
          config.flake.nixosModules.ami
          {nixpkgs.hostPlatform = system;}

          # The first Colmena push precedes activation of profile-basic.
          # Give the image the flake's cache trust without its other settings.
          {
            nix.settings = {
              substituters = nixConfig.extra-substituters;
              trusted-public-keys = nixConfig.extra-trusted-public-keys;
            };
          }

          # for sops with KMS
          inputs.cardano-parts.nixosModules.profile-common
          {programs.auth-keys-hub.enable = false;}
        ];
      }).config.system.build.amazonImage;
  };
}
