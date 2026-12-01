# Build a Cargo package for a Scarlet target with this repository's toolchain.
#
# This is the toolchain's half of building Scarlet software: the target, its
# standard library and offline dependencies. Projects own everything else
# (what to build, their Cargo configuration and any dependency fixes).
#
# One call is one `cargo build` (or `cargo rustc`) invocation. The result has
# `bin/<name>` for each binary and `lib/lib<name>.so` for the package's cdylib.
{
  pkgs,
  toolchain,
  # The standard library workspace's vendored crates (scarlet-rust-library-vendor),
  # which build-std resolves in addition to the project's lock.
  libraryVendor,
  name,
  src,
  # Directory inside `src` that Cargo runs from. Cargo configuration in it and
  # its parents applies as usual.
  dir ? ".",
  # The workspace's Cargo.lock, relative to `src`; null for a workspace whose
  # dependencies are all paths, which is then built without --locked.
  lockFile ? "Cargo.lock",
  # Hash of the vendored crates of `lockFile`.
  cargoHash ? null,
  # Shell commands run on a writable copy of the vendored crates ($vendor),
  # for dependency fixes a project needs.
  vendorFixup ? "",
  target,
  package ? null,
  bins ? [ ],
  # The package's cdylib, by its `lib.name`; built with --lib.
  libraries ? [ ],
  features ? [ ],
  defaultFeatures ? true,
  release ? true,
  # Cargo configuration files passed with --config.
  cargoConfigs ? [ ],
  extraCargoArgs ? [ ],
  # `cargo rustc` with these rustc arguments (a shell string expanded in the
  # build) instead of `cargo build`, for a single binary.
  rustcArgs ? null,
  # Environment and tools for build scripts.
  env ? { },
  nativeBuildInputs ? [ ],
  preBuild ? "",
  postInstall ? "",
}:
let
  inherit (pkgs) lib;
  profile = if release then "release" else "debug";
  locked = lockFile != null;

  vendored =
    if locked then
      pkgs.rustPlatform.fetchCargoVendor {
        inherit name;
        src = pkgs.runCommand "${name}-lock" { } "mkdir $out; cp ${src}/${lockFile} $out/Cargo.lock";
        hash = cargoHash;
      }
    else
      null;

  # One source-replacement config for both the project's crates and the
  # standard library's. fetchCargoVendor keeps each Git source revision in its
  # own directory, so a lock may pin one crate at two revisions.
  vendor = pkgs.runCommand "${name}-sources" { } ''
    vendor=$out
    mkdir -p $vendor/.cargo $vendor/source-registry-0
    ${lib.optionalString locked ''
      for dir in ${vendored}/source-*; do
        [ "$(basename "$dir")" = source-registry-0 ] || cp -R "$dir" "$vendor/"
      done
    ''}
    for crate in ${lib.optionalString locked "${vendored}/source-registry-0/*"} ${libraryVendor}/source-registry-0/*; do
      [ -e "$vendor/source-registry-0/$(basename "$crate")" ] || ln -s "$crate" "$vendor/source-registry-0/"
    done
    chmod -R u+w $vendor
    ${vendorFixup}
    substitute ${if locked then vendored else libraryVendor}/.cargo/config.toml \
      $vendor/.cargo/config.toml --subst-var-by vendor $vendor
  '';

  cargoArgs = lib.escapeShellArgs (
    [
      (if rustcArgs == null then "build" else "rustc")
      "--offline"
      "--target"
      target
    ]
    ++ lib.optional locked "--locked"
    ++ lib.optional release "--release"
    ++ lib.optionals (package != null) [ "--package" package ]
    ++ lib.concatMap (bin: [ "--bin" bin ]) bins
    ++ lib.optional (libraries != [ ]) "--lib"
    ++ lib.optional (!defaultFeatures) "--no-default-features"
    ++ lib.optionals (features != [ ]) [ "--features" (lib.concatStringsSep "," features) ]
    ++ extraCargoArgs
  );
  configArgs = lib.escapeShellArgs (lib.concatMap (config: [ "--config" "${config}" ]) cargoConfigs);
in
pkgs.stdenv.mkDerivation (
  env
  // {
    inherit name preBuild postInstall;
    passthru = { inherit bins libraries vendor; };
    dontUnpack = true;
    # cmake and ninja are tools for build scripts, not this derivation's phases.
    dontUseCmakeConfigure = true;
    dontUseNinjaBuild = true;
    dontUseNinjaInstall = true;
    # The wrapper's -fzero-call-used-regs breaks C dependencies for Scarlet.
    hardeningDisable = [ "zerocallusedregs" ];
    nativeBuildInputs = [
      toolchain
      pkgs.llvmPackages_21.clang-unwrapped
      pkgs.llvmPackages_21.bintools-unwrapped
      pkgs.python3
      pkgs.perl
      pkgs.flock
      pkgs.cmake
      pkgs.ninja
    ]
    ++ nativeBuildInputs;
    # cc-rs uses plain Clang for Scarlet C code; Scarlet has no Nix C toolchain.
    TARGET_CC = "${pkgs.llvmPackages_21.clang-unwrapped}/bin/clang";
    CFLAGS_riscv32gc_unknown_scarlet = "-march=rv32gc -mabi=ilp32d";
    RUSTC = "${toolchain}/bin/rustc";
    buildPhase = ''
      runHook preBuild
      # Cargo hashes the absolute path of a path dependency outside the
      # workspace root into symbol names. Linux builds always run in /build.
      # Elsewhere the build directory is random, so use a fixed path named after
      # this package, serialized by a lock file. Builds run as different build
      # users, so the directory and every tree left in it stay writable by all.
      if [ "$NIX_BUILD_TOP" = /build ]; then
        root=/build/source
      else
        base=/private/tmp/scarlet-rust-package
        mkdir -p "$base"
        chmod 0777 "$base" 2>/dev/null || true
        root=$base/${name}
        exec 9>>"$root.lock"
        chmod 0666 "$root.lock" 2>/dev/null || true
        flock 9
        trap 'rm -rf "$root"' EXIT
        rm -rf "$root"
      fi
      cp -R ${src} "$root"
      chmod -R a+rwX "$root"
      export CARGO_HOME="$TMPDIR/cargo-home"
      mkdir -p "$CARGO_HOME"
      cp ${vendor}/.cargo/config.toml "$CARGO_HOME/config.toml"
      export CARGO_TARGET_DIR="$TMPDIR/target"
      cd "$root/${dir}"
      # Panic locations embed source paths; trim them to package-relative ones.
      cargo -Z trim-paths ${configArgs} \
        --config 'profile.${profile}.trim-paths="all"' \
        ${cargoArgs}${lib.optionalString (rustcArgs != null) " -- ${rustcArgs}"}
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      built="$CARGO_TARGET_DIR/${target}/${profile}"
      ${lib.concatMapStringsSep "\n" (bin: ''install -Dm755 "$built/${bin}" "$out/bin/${bin}"'') bins}
      ${lib.concatMapStringsSep "\n" (
        library: ''install -Dm755 "$built/lib${library}.so" "$out/lib/lib${library}.so"''
      ) libraries}
      runHook postInstall
    '';
    dontStrip = true;
    dontPatchELF = true;
    dontFixup = true;
  }
)
