let
  version = "2.4.0";
in {
  perSystem = {
    lib,
    pkgs,
    ...
  }: {
    # nixpkgs lags well behind upstream
    packages.mcp-grafana = pkgs.buildGoModule {
      inherit version;
      pname = "mcp-grafana";

      src = pkgs.fetchFromGitHub {
        owner = "grafana";
        repo = "mcp-grafana";
        rev = "v${version}";
        hash = "sha256-Tz2BPBTaglVvmcpcVR2mC8mlh/68x6SDQ32K2FvEdKw=";
      };

      # Upstream requires Go >= 1.26.11 but only for toolchain patch fixes, not
      # language features
      postPatch = ''
        substituteInPlace go.mod --replace-fail "go 1.26.11" "go ${lib.getVersion pkgs.go}"
      '';

      vendorHash = "sha256-vdEHq742g4IkpIKqRNainCdRop4l60F5qdxQ9JFy1Cw=";

      subPackages = ["cmd/mcp-grafana"];

      meta = {
        homepage = "https://github.com/grafana/mcp-grafana";
        description = "MCP server for Grafana";
        mainProgram = "mcp-grafana";
      };
    };
  };
}
