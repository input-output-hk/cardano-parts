{
  perSystem = {
    lib,
    pkgs,
    ...
  }:
    with pkgs.python3Packages; {
      packages.ssh-config-json = buildPythonPackage {
        pname = "ssh-config-json";
        version = "1.0.1";
        src = pkgs.fetchFromGitHub {
          owner = "tubone24";
          repo = "ssh_config_json";
          rev = "12c75a0b70835d6b27d89e9d640c2a05a8fe67a9";
          hash = "sha256-XKjOnJw5fCSAjkNpZwz+hdrvdVZLfJezgtFOBBHeP+I=";
        };

        pyproject = true;
        build-system = [setuptools];

        propagatedBuildInputs = [docopt pycryptodome];

        patchPhase = ''
          ${pkgs.gnused}/bin/sed -i 's/pycryptodome==3.12.0/pycryptodome>=3.12.0/g' requirements.txt setup.cfg
        '';

        doCheck = false;

        meta = {
          homepage = "https://ssh-config-json.readthedocs.io/";
          description = "SSH Config JSON is dumping JSON for your ssh config include IdentityFiles and restoring those.";
          license = lib.licenses.mit;
        };
      };
    };
}
