# Build a Cargo package for a Scarlet target with this repository's toolchain.
#
# This is the toolchain's half of building Scarlet software: the target, its
# standard library and offline dependencies. Projects own everything else
# (what to build, their Cargo configuration and any dependency fixes).
#
# Cargo resolves the build into a plan (crate-plan.py), which is imported during
# evaluation; each crate of it is then a derivation of its own. A crate's inputs
# are its own source and what Cargo resolved for it, so packages share it across
# projects and lock files. The result has `bin/<name>` for each binary and
# `lib/lib<name>.so` for the package's cdylib.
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
  # Prebuilt offline sources (lib.vendorCargoDeps) in place of lockFile's,
  # to share one vendor tree between packages of a workspace.
  cargoDeps ? null,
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
  # Further rustc arguments (a shell string expanded in the build) for the
  # requested binary or cdylib itself, as `cargo rustc` passes them.
  rustcArgs ? null,
  # Environment and tools for build scripts. A crate's own compilation gets the
  # variables it names in its source.
  env ? { },
  nativeBuildInputs ? [ ],
  # Runs before the package's own build script, and before the requested
  # binaries and cdylibs are compiled.
  preBuild ? "",
  postInstall ? "",
}:
let
  inherit (pkgs) lib;
  locked = lockFile != null;
  library = "${toolchain}/lib/rustlib/src/rust/library";
  hostTriple = pkgs.stdenv.hostPlatform.rust.rustcTarget;

  vendor = if cargoDeps != null then cargoDeps else import ./cargo-deps.nix {
    inherit pkgs libraryVendor name;
    lockFile = if locked then "${src}/${lockFile}" else null;
    hash = cargoHash;
    fixup = vendorFixup;
  };

  cargoArgs =
    [
      "build"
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
    ++ extraCargoArgs;

  # The build as Cargo resolves it.
  planFile = pkgs.runCommand "${name}-plan.json" { nativeBuildInputs = [ pkgs.python3 toolchain ]; } ''
    cp -R ${src} "$TMPDIR/source"
    chmod -R u+w "$TMPDIR/source"
    export CARGO_HOME="$TMPDIR/cargo-home" RUSTC=${toolchain}/bin/rustc
    mkdir -p "$CARGO_HOME"
    cp ${vendor}/.cargo/config.toml "$CARGO_HOME/config.toml"
    python3 ${./crate-plan.py} --cargo ${toolchain}/bin/cargo --rustc ${toolchain}/bin/rustc \
      --root "$TMPDIR/source" --dir ${lib.escapeShellArg dir} --library ${library} \
      --vendor ${vendor} ${
        lib.concatStringsSep " " (
          lib.mapAttrsToList (origin: path: "--origin ${origin}=${path}") vendor.origins
        )
      } \
      --target ${target} \
      ${lib.escapeShellArgs (
        lib.concatMap (config: [ "--config" "${config}" ]) cargoConfigs
        ++ lib.concatMap (variable: [ "--env-name" variable ]) (lib.attrNames env)
      )} \
      -- ${lib.escapeShellArgs cargoArgs} > $out
  '';
  plan = lib.importJSON planFile;

  # A crate's source as a store path of its content alone. A local package
  # keeps its place in the project, with the files it reads around it.
  sourceOf =
    source:
    if source.kind == "std" then
      rec {
        root = library;
        dir = "${root}/${source.dir}";
        remap = "${library}=/rustc/library";
      }
    else if source.kind == "vendor" then
      rec {
        root = builtins.path {
          path = "${vendor.origins.${source.origin}}/${source.dir}";
          name = baseNameOf source.dir;
        };
        dir = root;
        remap = "${root}=${baseNameOf source.dir}";
      }
    else
      let
        base = "${src}";
        kept = [ source.dir ] ++ source.files;
        root = builtins.path {
          path = base;
          name = "source";
          filter =
            path: _:
            let
              relative = lib.removePrefix "${base}/" path;
            in
            lib.elem "." kept
            || lib.any (
              keep: relative == keep || lib.hasPrefix "${keep}/" relative || lib.hasPrefix "${relative}/" keep
            ) kept;
        };
      in
      {
        inherit root;
        dir = if source.dir == "." then root else "${root}/${source.dir}";
        remap = "${root}=.";
      };

  # A path in the configuration may lead to more files around it, so it points
  # into the whole project.
  providedEnv = lib.mapAttrs (
    _: value: if lib.isAttrs value then "${src}/${value.path}" else value
  ) plan.configEnv // env;

  # What a unit needs of those it depends on: libraries to find, and build
  # scripts whose native search paths the link needs.
  reach = map (
    unit:
    let
      direct = map (dep: dep.unit) unit.deps;
      add =
        index: result:
        let
          dep = lib.elemAt plan.units index;
          # Ordered by hash: indices differ between plans.
          key = "${dep.crateName}-${dep.hash}";
          below = lib.elemAt reach index;
        in
        if dep.kind == "lib" then
          {
            libraries = result.libraries // below.libraries // { ${key} = index; };
            scripts = result.scripts // below.scripts;
          }
        else if dep.kind == "proc-macro" then
          result // { libraries = result.libraries // { ${key} = index; }; }
        else if dep.kind == "run" then
          result // { scripts = result.scripts // { ${key} = index; }; }
        else
          result;
    in
    lib.foldr add { libraries = { }; scripts = { }; } direct
  ) plan.units;

  isRoot = index: lib.elem index plan.roots;
  # Runs of the build script of the package being built.
  rootScripts = lib.concatMap (
    index:
    lib.filter (dep: (lib.elemAt plan.units dep).kind == "run") (
      map (dep: dep.unit) (lib.elemAt plan.units index).deps
    )
  ) plan.roots;

  buildUnit =
    index: unit:
    let
      source = sourceOf unit.source;
      reached = lib.elemAt reach index;
      kindOf = dep: (lib.elemAt plan.units dep.unit).kind;
      depsOf = kinds: lib.filter (dep: lib.elem (kindOf dep) kinds) unit.deps;
      isRun = unit.kind == "run";
      scripts = depsOf [ "run" ];
      externs = map (
        dep:
        let
          built = lib.elemAt plan.units dep.unit;
          options = lib.optionalString (dep.options != "") "${dep.options}:";
          extension = if built.kind == "proc-macro" then pkgs.stdenv.hostPlatform.extensions.sharedLibrary else ".rlib";
        in
        "${options}${dep.extern}=${units.${toString dep.unit}}/lib/lib${built.crateName}-${built.hash}${extension}"
      ) (depsOf [ "lib" "proc-macro" ]);
      root = isRoot index && unit.final;
    in
    pkgs.stdenv.mkDerivation (
      lib.filterAttrs (variable: _: lib.elem variable unit.readsEnv) providedEnv
      // unit.env
      // unit.scriptEnv
      // {
        inherit (unit) name crateName edition main;
        unitKind = unit.kind;
        unitHash = unit.hash;
        targetName = unit.target;
        final = lib.optionalString unit.final "1";
        crateRoot = source.root;
        crateDir = source.dir;
        nativeBuildInputs = [
          toolchain
        ]
        ++ lib.optionals isRun (
          [
            pkgs.llvmPackages_21.clang-unwrapped
            pkgs.llvmPackages_21.bintools-unwrapped
            pkgs.python3
            pkgs.perl
            pkgs.cmake
            pkgs.ninja
          ]
          ++ nativeBuildInputs
        )
        ++ lib.optionals (root && preBuild != "") ([ pkgs.python3 ] ++ nativeBuildInputs);
        buildCommand =
          lib.optionalString (lib.elem index rootScripts && preBuild != "") "${preBuild}\n"
          + "source ${./crate-unit.sh}";
        # The wrapper's -fzero-call-used-regs breaks C dependencies for Scarlet.
        hardeningDisable = [ "zerocallusedregs" ];
        RUSTC = "${toolchain}/bin/rustc";
      }
      // lib.optionalAttrs isRun {
        inherit hostTriple;
        unitTarget = if unit.host then hostTriple else target;
        CARGO = "${toolchain}/bin/cargo";
        RUSTDOC = "${toolchain}/bin/rustdoc";
        # cc-rs uses plain Clang for Scarlet C code; Scarlet has no Nix C toolchain.
        TARGET_CC = "${pkgs.llvmPackages_21.clang-unwrapped}/bin/clang";
        CFLAGS_riscv32gc_unknown_scarlet = "-march=rv32gc -mabi=ilp32d";
        buildScript = units.${toString (lib.head (depsOf [ "build-script" ])).unit};
        linkedScripts = lib.concatMapStrings (
          dep:
          let
            links = (lib.elemAt plan.units dep.unit).links;
          in
          lib.optionalString (links != null) "${links} ${units.${toString dep.unit}}\n"
        ) scripts;
      }
      // lib.optionalAttrs (!isRun) {
        preBuild = lib.optionalString root preBuild;
        extraRustcArgs = lib.optionalString (root && rustcArgs != null) rustcArgs;
        scriptOutput = lib.optionalString (scripts != [ ]) "${units.${toString (lib.head scripts).unit}}";
        nativeScripts = map (dep: units.${toString dep}) (lib.attrValues reached.scripts);
        rustcFlags = lib.concatStringsSep "\n" (
          unit.args
          # Only a plain cdylib is looked up by its bare name.
          ++ lib.optionals (lib.elem unit.kind [ "lib" "proc-macro" ]) [ "-C" "extra-filename=-${unit.hash}" ]
          ++ [ "--remap-path-prefix=${source.remap}" ]
          ++ lib.concatMap (extern: [ "--extern" extern ]) externs
          ++ lib.concatMap (dep: [ "-L" "dependency=${units.${toString dep}}/lib" ]) (
            lib.attrValues reached.libraries
          )
        );
      }
    );

  units = lib.listToAttrs (
    lib.imap0 (index: unit: lib.nameValuePair (toString index) (buildUnit index unit)) plan.units
  );
  rootUnits = map (index: units.${toString index}) (
    lib.filter (index: (lib.elemAt plan.units index).final) plan.roots
  );
in
pkgs.stdenvNoCC.mkDerivation (
  env
  // {
    inherit name postInstall nativeBuildInputs;
    passthru = {
      inherit bins libraries vendor units;
      plan = planFile;
    };
    buildCommand = ''
      runHook preInstall
      find_unit() {
        for unit in ${toString rootUnits}; do
          for file in "$unit"/$1; do [ ! -e "$file" ] || { echo "$file"; return; }; done
        done
        echo "$1 was not built" >&2
        return 1
      }
      ${lib.concatMapStringsSep "\n" (bin: ''file=$(find_unit "bin/${bin}"); install -Dm755 "$file" "$out/bin/${bin}"'') bins}
      ${lib.concatMapStringsSep "\n" (library: ''
        file=$(find_unit "lib/lib${library}.so" 2>/dev/null || find_unit "lib/lib${library}-*.so")
        install -Dm755 "$file" "$out/lib/lib${library}.so"'') libraries}
      runHook postInstall
    '';
  }
)
