{
  description = "climux - terminal multiplexer";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  inputs.flake-utils.url = "github:numtide/flake-utils";

  outputs = { self, nixpkgs, flake-utils }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = import nixpkgs { inherit system; };
      in {
        packages.default = pkgs.stdenv.mkDerivation {
          pname = "climux";
          version = "0.1.0";
          src = ./.;
          nativeBuildInputs = [ pkgs.zig_0_16 pkgs.pkg-config ];
          buildPhase = ''
            export HOME=$TMPDIR
            zig build -Doptimize=ReleaseSmall --prefix $out
          '';
          dontInstall = true;
        };
        apps.default = {
          type = "app";
          program = "${self.packages.${system}.default}/bin/climux";
        };
      });
}
