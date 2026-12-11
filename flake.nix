{
  description = "Development shell for Sturdy";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { flake-utils, nixpkgs, ... }:
    flake-utils.lib.eachSystem [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ] (system:
      let
        pkgs = nixpkgs.legacyPackages.${system};
        beamPackages = pkgs.beamMinimal29Packages;
      in
      {
        devShells.default = pkgs.mkShell {
          packages = [ beamPackages.erlang beamPackages.elixir_1_20 pkgs.git pkgs.just ];
          LANG = "C.UTF-8";
          shellHook = ''
            export MIX_HOME="$PWD/.nix-mix"
            export HEX_HOME="$PWD/.nix-hex"
            export PATH="$MIX_HOME/bin:$MIX_HOME/escripts:$PATH"
          '';
        };
      });
}
