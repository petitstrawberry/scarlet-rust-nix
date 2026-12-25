{
  lib,
  stdenv,
  callPackage,
  llvmPackages,
  ninja,
  bootstrapRust,
  nixpkgsPath,
  vendoredRustSrc,
  rustRev,
  hostTriple,
  targetTriples,
  noOptimizedCompilerBuiltinsTargetTriples,
}:

let
  version = builtins.substring 0 12 rustRev;
  allTargets = [ hostTriple ] ++ targetTriples;
  targetList = lib.concatStringsSep "," allTargets;
  targetManifest = lib.concatMapStringsSep "\n" (target: ''"${target}",'') targetTriples;
  toolchainTools = [
    "rustc"
    "cargo"
    "rustdoc"
    "rustfmt"
    "clippy"
    "rust-analyzer"
    "rust-analyzer-proc-macro-srv"
  ];
  toolchainToolList = lib.concatStringsSep "," toolchainTools;
  expectedBinTools = [
    "rustc"
    "cargo"
    "rustdoc"
    "rustfmt"
    "cargo-fmt"
    "clippy-driver"
    "cargo-clippy"
    "rust-analyzer"
  ];
  targetConfigureFlags = lib.concatMap (target: [
    "--set=target.${target}.optimized-compiler-builtins=false"
  ]) noOptimizedCompilerBuiltinsTargetTriples;
  startupToolFlags = lib.concatMap (target: [
    "--set=target.${target}.cc=${lib.getExe' llvmPackages.clang-unwrapped "clang"}"
    "--set=target.${target}.linker=${lib.getExe' llvmPackages.lld "lld"}"
    "--set=target.${target}.rpath=false"
  ]) (lib.filter (target:
    lib.hasSuffix "-unknown-scarlet" target
    && (
      lib.hasPrefix "aarch64-" target
      || lib.hasPrefix "riscv64" target
      || lib.hasPrefix "x86_64-" target
    )
  ) targetTriples);

  baseRustc = callPackage "${nixpkgsPath}/pkgs/development/compilers/rust/rustc.nix" {
    inherit version;
    sha256 = lib.fakeHash;
    cargo = bootstrapRust;
    rustc = bootstrapRust;
    rustfmt = bootstrapRust;
    withBundledLLVM = false;
    enableRustcDev = false;
    fastCross = false;
    llvmShared = llvmPackages.llvm;
    llvmSharedForBuild = llvmPackages.llvm;
    llvmSharedForHost = llvmPackages.llvm;
    llvmSharedForTarget = llvmPackages.llvm;
    inherit llvmPackages;
    patches = [ ];
  };

  keepNixpkgsConfigureFlag =
    flag:
    !(
      lib.hasPrefix "--release-channel=" flag
      || lib.hasPrefix "--target=" flag
      || lib.hasPrefix "--tools=" flag
      || lib.hasPrefix "--set=build.rustfmt=" flag
      || lib.hasInfix "target.wasm32-" flag
      || lib.hasInfix "target.wasm32v1-" flag
      || lib.hasInfix "target.bpfel-" flag
      || lib.hasInfix "target.bpfeb-" flag
      || flag == "--enable-profiler"
    );
in
baseRustc.overrideAttrs (old: {
  pname = "scarlet-rustc";
  inherit version;

  src = vendoredRustSrc;

  # Nixpkgs' x86_64 host linker policy must not disable LLD for Scarlet std.
  # Keep it for stage0 bootstrap and host crates; Scarlet uses stage1 or later.
  env =
    let
      inheritedFlags = lib.splitString " " old.env.RUSTFLAGS;
      isHostLinkerFlag = flag: lib.elem flag [
        "-Clinker-features=-lld"
        "-Clink-self-contained=-linker"
      ];
      hostLinkerFlags = lib.concatStringsSep " " (lib.filter isHostLinkerFlag inheritedFlags);
    in
    old.env // lib.optionalAttrs (hostTriple == "x86_64-unknown-linux-gnu") {
      RUSTFLAGS = lib.concatStringsSep " " (lib.filter (flag: !isHostLinkerFlag flag) inheritedFlags);
      RUSTFLAGS_BOOTSTRAP = hostLinkerFlags;
      CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_RUSTFLAGS = hostLinkerFlags;
    };

  nativeBuildInputs = old.nativeBuildInputs ++ [
    ninja
  ];

  dontUseNinjaBuild = true;
  dontUseNinjaInstall = true;
  dontUseNinjaCheck = true;

  hardeningDisable = (old.hardeningDisable or [ ]) ++ [
    "zerocallusedregs"
  ];

  configureFlags =
    lib.filter keepNixpkgsConfigureFlag old.configureFlags
    ++ [
      "--release-channel=nightly"
      "--set=build.locked-deps=true"
      "--set=build.patch-binaries-for-nix=true"
      "--set=build.rustfmt=${bootstrapRust}/bin/rustfmt"
      "--set=llvm.download-ci-llvm=false"
      "--set=rust.deny-warnings=false"
      "--set=rust.download-rustc=false"
      "--target=${targetList}"
      "--tools=${toolchainToolList}"
    ]
    ++ targetConfigureFlags
    ++ startupToolFlags;

  postPatch = ''
    patchShebangs src/etc

    # The fetcher records the pinned commit before removing .git. Preserve
    # its real date: nightly version parsers reject a fabricated "unknown".
    test "$(sed -n '1p' git-commit-info)" = '${rustRev}'
    sed -n '3p' git-commit-info | grep -Ex '[0-9]{4}-[0-9]{2}-[0-9]{2}'

    if [ ! -f .cargo/config.toml ]; then
      mkdir -p .cargo
      cat > .cargo/config.toml <<\EOF
    [source.crates-io]
    replace-with = "vendored-sources"
    [source.vendored-sources]
    directory = "vendor"
    EOF
    fi
  ''
  + lib.optionalString stdenv.hostPlatform.isDarwin ''
    substituteInPlace compiler/rustc_codegen_ssa/src/back/link.rs \
      --replace-fail "/usr/bin/strip" "${lib.getExe' llvmPackages.llvm "llvm-strip"}"
  '';

  postInstall = old.postInstall + ''
    rm -rf "$out/lib/rustlib/src/rust"
    mkdir -p "$out/lib/rustlib/src/rust"
    cp -R library "$out/lib/rustlib/src/rust/library"

    cat > "$out/manifest.toml" <<EOF
    schema = 1
    rust_commit = "${rustRev}"
    host = "${hostTriple}"
    targets = [
    ${targetManifest}
    ]
    EOF

    mkdir -p "$out/bin" "$out/lib/rustlib/${hostTriple}/bin"
    ln -sf ${lib.getExe' llvmPackages.lld "lld"} "$out/bin/rust-lld"
    ln -sf ${lib.getExe' llvmPackages.lld "lld"} "$out/lib/rustlib/${hostTriple}/bin/rust-lld"
  '';

  requiredSystemFeatures = [ ];

  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck

    test -x "$out/bin/rustc"
    test -x "$out/bin/cargo"
    for tool in ${lib.escapeShellArgs expectedBinTools}; do
      test -x "$out/bin/$tool"
    done
    test -x "$out/bin/rust-analyzer-proc-macro-srv" \
      || test -x "$out/libexec/rust-analyzer-proc-macro-srv"
    test -f "$out/manifest.toml"
    "$out/bin/rustc" -vV | grep -Fx 'commit-hash: ${rustRev}'
    "$out/bin/rustc" -vV | grep -Fx "commit-date: $(sed -n '3p' git-commit-info)"
    test -f "$out/lib/rustlib/src/rust/library/Cargo.lock"
    test -x "$out/lib/rustlib/${hostTriple}/bin/rust-lld"

    for target in ${lib.escapeShellArgs allTargets}; do
      test -d "$out/lib/rustlib/$target/lib"
      find "$out/lib/rustlib/$target/lib" -maxdepth 1 -name 'libstd-*.rlib' -type f | grep -q .
    done

    # Run the native import contract on the freshly built compiler/sysroots.
    # Older pinned sources predate this contract; compiler updates that carry
    # it must pass for both native 64-bit targets before cache publication.
    if [ -f library/rtstartup/test-scarlet-loader-imports.py ]; then
      python3 library/rtstartup/test-scarlet-loader-imports.py \
        --rustc "$out/bin/rustc" --readelf ${llvmPackages.llvm}/bin/llvm-readelf
    fi

    "$out/bin/rustc" -vV

    runHook postInstallCheck
  '';

  passthru = (old.passthru or { }) // {
    inherit vendoredRustSrc;
  };

  meta = {
    description = "Scarlet Rust fork toolchain";
    homepage = "https://github.com/petitstrawberry/rust";
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
      "aarch64-darwin"
    ];
  };
})
