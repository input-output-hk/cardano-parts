{
  perSystem = {
    pkgs,
    lib,
    ...
  }: {
    packages.ssm-session-manager-plugin = let
      inherit (pkgs) ssm-session-manager-plugin fetchFromGitHub;
      # Until nixpkgs catches up, use a newer plugin to improve SSH session
      # stability and throughput when transferring large Nix closures over SSM.
      version = "1.2.936.0";
    in
      if lib.versionAtLeast ssm-session-manager-plugin.version version
      then ssm-session-manager-plugin
      else
        ssm-session-manager-plugin.overrideAttrs (old: {
          inherit version;
          src = fetchFromGitHub {
            owner = "aws";
            repo = "session-manager-plugin";
            rev = version;
            hash = "sha256-BABDc4L8mB4SavFEoygEQ5VWb+q8JV9SBlY15HK/9dk=";
          };

          # Use the tag's bundled Go dependencies instead of nixpkgs' SDK v1 patch.
          patches = [];
          postPatch = "";
          vendorHash = null;
          preBuild =
            ''
              export GO111MODULE=off
              export GOPATH="$PWD/vendor"
              mkdir -p "$GOPATH/src/github.com/aws/session-manager-plugin"
              cp -r src "$GOPATH/src/github.com/aws/session-manager-plugin/"
              cd "$GOPATH/src/github.com/aws/session-manager-plugin"
            ''
            + old.preBuild;
        });
  };
}
