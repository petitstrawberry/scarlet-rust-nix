{
  description = "Nix-packaged Scarlet Rust toolchain";

  nixConfig = {
    extra-substituters = [ "https://scarlet-rust-toolchain.cachix.org" ];
    extra-trusted-public-keys = [
      "scarlet-rust-toolchain.cachix.org-1:p+coBExi0nNTIvWF/oM9H9/1/GhwFtqGZ2Vs+4pYl6o="
    ];
  };

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      rust-overlay,
    }:
    let
      lib = nixpkgs.lib;
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];

      hostTriples = {
        x86_64-linux = "x86_64-unknown-linux-gnu";
        aarch64-linux = "aarch64-unknown-linux-gnu";
        aarch64-darwin = "aarch64-apple-darwin";
      };

      scarletTargetTriples = [
        "riscv32gc-unknown-scarlet"
        "riscv64gc-unknown-scarlet"
        "aarch64-unknown-scarlet"
        "x86_64-unknown-scarlet"
      ];

      upstreamTargetTriples = [
        "riscv64gc-unknown-none-elf"
        "aarch64-unknown-none"
        "wasm32-unknown-unknown"
        "wasm32-wasip1"
      ];

      nixpkgsCompilerTargetTriples = [
        "wasm32-unknown-unknown"
      ];
      targetTriples = scarletTargetTriples ++ upstreamTargetTriples;
      noStdTargetTriples = [
        "riscv64gc-unknown-none-elf"
        "aarch64-unknown-none"
      ];
      noOptimizedCompilerBuiltinsTargetTriples = scarletTargetTriples ++ nixpkgsCompilerTargetTriples;

      rustRev = "1c81bcf8e902c87452a7e7d0331bb3a4fb30a825";
      rustHash = "sha256-v48F6w/6fBoVB3PdQTu3aV1kJ6rFnN5B0X4XY0wPfW4=";
      # Vendored crates of library/Cargo.lock at rustRev; update with rustRev.
      libraryVendorHash = "sha256-8XV6J9hMZ9cQ1I6GxEtF3WaOeqaE+WkMTc67mV6O60g=";

      forAllSystems = f: lib.genAttrs systems (system: f system);
    in
    {
      # Build a Cargo package for a Scarlet target; see nix/rust-package.nix.
      #   scarlet-rust-nix.lib.buildRustPackage {
      #     inherit pkgs; name = "hello"; src = ./.; cargoHash = "sha256-...";
      #     target = "aarch64-unknown-scarlet"; bins = [ "hello" ];
      #   }
      lib.buildRustPackage =
        { pkgs, ... }@args:
        let
          packages = self.packages.${pkgs.stdenv.hostPlatform.system};
        in
        import ./nix/rust-package.nix (
          {
            toolchain = packages.scarlet-rust-toolchain;
            libraryVendor = packages.scarlet-rust-library-vendor;
          }
          // args
        );

      # Offline Cargo sources for a lock plus the standard library; see
      # nix/cargo-deps.nix. Useful where a tool other than buildRustPackage
      # runs Cargo, such as scarlet-sdk's lib.mkKernel (cargoConfig).
      lib.vendorCargoDeps =
        { pkgs, ... }@args:
        import ./nix/cargo-deps.nix (
          {
            libraryVendor = self.packages.${pkgs.stdenv.hostPlatform.system}.scarlet-rust-library-vendor;
          }
          // args
        );

      packages = forAllSystems (
        system:
        let
          pkgs = import nixpkgs {
            inherit system;
            overlays = [ rust-overlay.overlays.default ];
          };
          bootstrapRust = pkgs.rust-bin.nightly."2025-12-31".default.override {
            extensions = [
              "rust-src"
              "llvm-tools-preview"
            ];
          };
          rustSrc = pkgs.fetchgit {
            url = "https://github.com/petitstrawberry/rust.git";
            rev = rustRev;
            fetchSubmodules = true;
            deepClone = false;
            leaveDotGit = false;
            # Record bootstrap's tarball metadata before fetchgit removes .git.
            # The pinned commit supplies the date for every host and native build.
            postCheckout = ''
              test "$(git -C "$out" rev-parse HEAD)" = "${rustRev}"
              git -C "$out" log -1 --date=short --abbrev=9 \
                --format='%H%n%h%n%cd' > "$out/git-commit-info"
            '';
            hash = rustHash;
          };
          llvmPackages = pkgs.llvmPackages_21;
          vendoredRustSrc = pkgs.callPackage ./nix/vendor-rust-src.nix {
            inherit bootstrapRust rustRev;
            rust-src = rustSrc;
          };
          scarlet-rustc = pkgs.callPackage ./nix/build-toolchain.nix {
            inherit vendoredRustSrc rustRev noOptimizedCompilerBuiltinsTargetTriples;
            inherit bootstrapRust llvmPackages;
            nixpkgsPath = pkgs.path;
            hostTriple = hostTriples.${system};
            targetTriples = scarletTargetTriples ++ nixpkgsCompilerTargetTriples;
          };
          targetStdScopes = {
            riscv64gc-unknown-none-elf = pkgs.pkgsCross.riscv64-embedded.buildPackages;
            aarch64-unknown-none = pkgs.pkgsCross.aarch64-embedded.buildPackages;
            wasm32-wasip1 = pkgs.pkgsCross.wasi32.buildPackages;
          };
          targetStdPackages = lib.mapAttrsToList (target: scope: {
            inherit target;
            package = scope.callPackage ./nix/build-target-std.nix {
              inherit
                bootstrapRust
                vendoredRustSrc
                rustRev
                llvmPackages
                ;
              nixpkgsPath = pkgs.path;
              baseRustc = scarlet-rustc;
            };
          }) targetStdScopes;
          scarlet-rust-toolchain = pkgs.callPackage ./nix/combine-toolchain.nix {
            inherit
              rustRev
              targetTriples
              noStdTargetTriples
              targetStdPackages
              ;
            baseToolchain = scarlet-rustc;
            hostTriple = hostTriples.${system};
          };
        in
        {
          scarlet-rust-source = rustSrc;
          # Exposed separately for the experimental native-host Actions build.
          # Existing toolchain outputs and their source pins remain unchanged.
          scarlet-bootstrap-rust = bootstrapRust;
          scarlet-llvm = llvmPackages.llvm;
          scarlet-lld = llvmPackages.lld;
          scarlet-clang = llvmPackages.clang-unwrapped;
          scarlet-rust-vendored-src = vendoredRustSrc;
          scarlet-rust-bootstrap-cargo-deps = vendoredRustSrc;
          inherit scarlet-rustc;
          inherit scarlet-rust-toolchain;
          # Crates of the standard library workspace, for build-std in offline
          # project builds (lib.buildRustPackage). It depends only on the lock
          # in the toolchain's rust-src.
          scarlet-rust-library-vendor = pkgs.rustPlatform.fetchCargoVendor {
            name = "scarlet-rust-library";
            src = pkgs.runCommand "scarlet-rust-library-lock" { } ''
              mkdir $out
              cp ${scarlet-rust-toolchain}/lib/rustlib/src/rust/library/Cargo.lock $out/
            '';
            hash = libraryVendorHash;
          };
          default = scarlet-rust-toolchain;
        }
      );

      devShells = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
          packages = self.packages.${system};
          llvm = pkgs.llvmPackages_21;
        in
        {
          native-host = pkgs.mkShell {
            packages = [
              packages.scarlet-bootstrap-rust
              llvm.clang
              llvm.llvm
              llvm.lld
              pkgs.python3
              pkgs.git
              pkgs.rsync
              pkgs.perl
              pkgs.cmake
              pkgs.ninja
              pkgs.pkg-config
              pkgs.zlib
              pkgs.zstd
              # Static build-host LLVM exposes -lxml2 via --system-libs.
              pkgs.libxml2
              pkgs.openssl
            ];
            SCARLET_BOOTSTRAP = packages.scarlet-bootstrap-rust;
            SCARLET_VENDORED_SOURCE = packages.scarlet-rust-vendored-src;
            SCARLET_LLVM_CONFIG = "${llvm.llvm.dev}/bin/llvm-config";
            SCARLET_CLANG = "${llvm.clang-unwrapped}/bin/clang";
            SCARLET_CLANGXX = "${llvm.clang-unwrapped}/bin/clang++";
            SCARLET_LLVM_AR = "${llvm.llvm}/bin/llvm-ar";
            SCARLET_NATIVE_LINKER = "${llvm.lld}/bin/ld.lld";
            SCARLET_RUST_REV = rustRev;
          };
        }
      );

      checks = forAllSystems (
        system:
        let
          toolchain = self.packages.${system}.scarlet-rust-toolchain;
          vendoredSource = self.packages.${system}.scarlet-rust-vendored-src;
          pkgs = import nixpkgs { inherit system; };
          allCheckedTargets = [ hostTriples.${system} ] ++ targetTriples;
          stdCheckedTargets = [
            hostTriples.${system}
          ]
          ++ (lib.subtractLists noStdTargetTriples targetTriples);
        in
        {
          # lib.buildRustPackage on a workspace with a build script, a proc
          # macro, two binaries and a cdylib.
          rust-package =
            let
              package = self.lib.buildRustPackage {
                inherit pkgs;
                name = "crates-app";
                src = ./nix/tests/crates;
                # The lock has path dependencies only.
                cargoHash = "sha256-tQIhVRABS81GbbkqL1adTPtghNzOJ2GqD+Z+6MOflyY=";
                target = "aarch64-unknown-scarlet";
                package = "crates-app";
                bins = [ "crates-app" "other-tool" ];
                libraries = [ "crates_app" ];
                env.CRATES_TEST_ENV = "crates-test-env";
                preBuild = "export CRATES_TEST_PRE_BUILD=yes";
                postInstall = "python3 --version && llvm-readelf --version";
              };
            in
            pkgs.runCommand "scarlet-rust-package-check" { } ''
              grep -q crates-shared-marker ${package}/bin/crates-app
              grep -q crates-test-env ${package}/bin/other-tool
              ${pkgs.llvmPackages_21.llvm}/bin/llvm-nm -D --defined-only \
                ${package}/lib/libcrates_app.so | grep -q crates_app_answer
              touch $out
            '';
          manifest = pkgs.runCommand "scarlet-rust-toolchain-manifest-check" { } ''
            test -x ${toolchain}/bin/rustc
            test -x ${toolchain}/bin/cargo
            for tool in rustc cargo rustdoc rustfmt cargo-fmt clippy-driver cargo-clippy rust-analyzer; do
              test -x ${toolchain}/bin/$tool
            done
            test -x ${toolchain}/bin/rust-analyzer-proc-macro-srv \
              || test -x ${toolchain}/libexec/rust-analyzer-proc-macro-srv
            test -f ${toolchain}/manifest.toml
            test -f ${toolchain}/lib/rustlib/src/rust/library/Cargo.lock
            for target in ${lib.escapeShellArgs allCheckedTargets}; do
              test -d ${toolchain}/lib/rustlib/$target/lib
              find ${toolchain}/lib/rustlib/$target/lib -maxdepth 1 -name 'libcore-*.rlib' -type f | grep -q .
            done
            for target in ${lib.escapeShellArgs stdCheckedTargets}; do
              find ${toolchain}/lib/rustlib/$target/lib -maxdepth 1 -name 'libstd-*.rlib' -type f | grep -q .
            done
            ${toolchain}/bin/rustc -vV
            touch $out
          '';
          rustversion = pkgs.runCommand "scarlet-rust-toolchain-rustversion-check" {
            nativeBuildInputs = [ pkgs.stdenv.cc ];
          } ''
            export RUSTC=${toolchain}/bin/rustc
            export HOST=${hostTriples.${system}}
            export OUT_DIR="$PWD/rustversion-output"
            mkdir -p "$OUT_DIR"
            # Exercise the actual consumer parser from the pinned vendor tree.
            for crate in ${vendoredSource}/vendor/rustversion*; do
              test -f "$crate/build/build.rs"
              "$RUSTC" --edition=2018 --crate-name rustversion_build \
                "$crate/build/build.rs" -o rustversion-build
              ./rustversion-build
              grep -F 'crate::version::Channel::Nightly(' "$OUT_DIR/version.expr"
            done
            touch "$out"
          '';
        }
      );
    };
}
