{
  description = "shellfault toolchain and bash matrix";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    zig-overlay.url = "github:mitchellh/zig-overlay";
  };

  outputs = { self, nixpkgs, zig-overlay }:
    let
      systems = [ "aarch64-darwin" "x86_64-linux" "aarch64-linux" ];
      forAllSystems = nixpkgs.lib.genAttrs systems;

      zigFallbackFor = pkgs: system:
        let
          source = {
            aarch64-darwin = {
              url = "https://ziglang.org/download/0.17.1/zig-aarch64-macos-0.17.1.tar.xz";
              hash = "sha256-dfG8eh6YUvF+yaDBiV92fE7FbUa8ioNJIO7OHQNZ3Y0=";
            };
            x86_64-linux = {
              url = "https://ziglang.org/download/0.17.1/zig-x86_64-linux-0.17.1.tar.xz";
              hash = "sha256-NYGGPjy8/Q/ODvxoLOfp6T2pZmipd3kdNWom0qfpsXo=";
            };
            aarch64-linux = {
              url = "https://ziglang.org/download/0.17.1/zig-aarch64-linux-0.17.1.tar.xz";
              hash = "sha256-oVRtVkbrGEQ3kY1mNcprdioOiJ6sCc73IO56HtP+d5U=";
            };
          }.${system};
        in
        pkgs.stdenvNoCC.mkDerivation {
          pname = "zig";
          version = "0.17.1";
          src = pkgs.fetchurl source;
          dontConfigure = true;
          dontBuild = true;
          installPhase = ''
            runHook preInstall
            mkdir -p "$out/bin"
            cp zig "$out/bin/zig"
            cp -R lib "$out/lib"
            if [ -d doc ]; then
              cp -R doc "$out/doc"
            fi
            runHook postInstall
          '';
        };

      # The Lua dependency of build.zig.zon, fetched by Nix so the build needs no network. Zig finds it
      # under zig-pkg/ by the package hash the manifest declares.
      luaPkgHash = "N-V-__8AAMubGQDGjqYOjiMukLr_HqNjQLPBnQBfI_jB0K-r";
      luaTarball = pkgs: pkgs.fetchurl {
        url = "https://github.com/lua/lua/archive/refs/tags/v5.4.8.tar.gz";
        hash = "sha256-2Ftwpl9DxdIlSUTVjWJegiyOLhDZxqO9m1tlfkY3ahk=";
      };

      mkShellfault = pkgs: zig:
        pkgs.stdenvNoCC.mkDerivation {
          pname = "shellfault";
          version = "0.2.0";
          src = nixpkgs.lib.fileset.toSource {
            root = ./.;
            fileset = nixpkgs.lib.fileset.unions [ ./build.zig ./build.zig.zon ./src ];
          };
          nativeBuildInputs = [ zig ];
          dontConfigure = true;
          buildPhase = ''
            runHook preBuild
            export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global-cache"
            mkdir -p "zig-pkg/${luaPkgHash}"
            tar -xzf ${luaTarball pkgs} -C "zig-pkg/${luaPkgHash}" --strip-components=1
            zig build -Doptimize=ReleaseSafe -Dcommit=${self.shortRev or self.dirtyShortRev or "unknown"} \
              --prefix "$out"
            runHook postBuild
          '';
          dontInstall = true;
          meta = {
            description = "Crash-tests and failure-tests Bash scripts";
            mainProgram = "shellfault";
          };
        };

      mkPkgs = system:
        import nixpkgs {
          inherit system;
          overlays = [ zig-overlay.overlays.default ];
        };
    in
    {
      packages = forAllSystems (system:
        let
          pkgs = mkPkgs system;
          bashMatrix = import ./nix/bash.nix {
            inherit pkgs system;
            lib = nixpkgs.lib;
          };
          zig =
            if pkgs ? zigpkgs && pkgs.zigpkgs ? "0.17.1"
            then pkgs.zigpkgs."0.17.1"
            else zigFallbackFor pkgs system;
        in
        rec {
          default = shellfault;
          shellfault = mkShellfault pkgs zig;
          bashes = bashMatrix.bashes;
          zig-0_17_1 = zig;
        });

      devShells = forAllSystems (system:
        let
          pkgs = mkPkgs system;
          bashMatrix = import ./nix/bash.nix {
            inherit pkgs system;
            lib = nixpkgs.lib;
          };
          zig =
            if pkgs ? zigpkgs && pkgs.zigpkgs ? "0.17.1"
            then pkgs.zigpkgs."0.17.1"
            else zigFallbackFor pkgs system;
        in
        {
          default = pkgs.mkShell {
            packages = [
              zig
              pkgs.bats
              pkgs.shellcheck
              pkgs.jq
              # xmllint, for the JUnit report test
              pkgs.libxml2.bin
              pkgs.actionlint
              bashMatrix.bashes
            ];
            SF_TEST_BASHES = bashMatrix.sfTestBashes;
          };
        });
    };
}
