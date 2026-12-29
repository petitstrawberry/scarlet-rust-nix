# Offline sources for a Cargo.lock plus the standard library workspace, which
# build-std resolves as well. The result holds the crates and
# `.cargo/config.toml`, a source-replacement config to pass to Cargo (for
# example with --config, or as the SDK's kernel build --cargo-config).
{
  pkgs,
  # The standard library workspace's vendored crates (scarlet-rust-library-vendor).
  libraryVendor,
  name,
  # A Cargo.lock, or null for a workspace whose dependencies are all paths.
  lockFile,
  # Hash of the vendored crates of `lockFile`.
  hash ? null,
  # Shell commands run on the writable sources ($vendor), for fixes a
  # project needs in its dependencies.
  fixup ? "",
}:
let
  inherit (pkgs) lib;
  locked = lockFile != null;
  registry = "source-registry-0";
  # fetchCargoVendor keeps each Git source revision in its own directory, so a
  # lock may pin one crate at two revisions.
  vendored = pkgs.rustPlatform.fetchCargoVendor {
    inherit name hash;
    src = pkgs.runCommand "${name}-lock" { } "mkdir $out; cp ${lockFile} $out/Cargo.lock";
  };
  # Where each crate comes from. A project's fixes are kept as copies of just
  # the crates they change: registering whole vendor trees again is slow.
  # rust-package.nix cuts crates from these instead of from the result, whose
  # references every crate would inherit and so differ with every lock file.
  origins = {
    library = libraryVendor;
  }
  // lib.optionalAttrs locked { inherit vendored; }
  // lib.optionalAttrs (fixup != "") { inherit fixed; };
  fixed = pkgs.runCommand "${name}-fixed-crates" { } ''
    vendor=$TMPDIR/vendor
    mkdir -p $out $vendor/${registry}
    ${lib.optionalString locked "for tree in ${vendored}/source-*; do [ ! -e $tree ] || cp -R $tree $vendor/; done"}
    chmod -R u+w $vendor
    for crate in ${libraryVendor}/${registry}/*; do
      [ -e "$vendor/${registry}/''${crate##*/}" ] || cp -R "$crate" $vendor/${registry}/
    done
    chmod -R u+w $vendor
    touch $TMPDIR/copied
    ${fixup}
    # Keep the crates with anything changed since, by ctime: copying a file
    # over another can preserve its mtime.
    cd $vendor
    find . -mindepth 2 -newercm $TMPDIR/copied | cut -d/ -f2,3 | sort -u | while read -r crate; do
      [ -d "$crate" ] || continue
      mkdir -p "$out/''${crate%/*}"
      cp -R "$crate" "$out/$crate"
    done
  '';
in
pkgs.runCommand "${name}-sources" { passthru = { inherit origins; }; } ''
  mkdir -p $out/.cargo $out/${registry}
  # The first origin that has a crate provides it.
  for origin in ${
    lib.concatMapStringsSep " " (origin: "${origins.${origin}}") (
      lib.filter (origin: origins ? ${origin}) [ "fixed" "vendored" "library" ]
    )
  }; do
    for tree in $origin/source-*; do
      [ -d "$tree" ] || continue
      mkdir -p "$out/''${tree##*/}"
      for crate in "$tree"/*; do
        link=$out/''${tree##*/}/''${crate##*/}
        [ ! -d "$crate" ] || [ -e "$link" ] || missing+=("$crate")
      done
      [ -z "''${missing[*]}" ] || ln -s "''${missing[@]}" "$out/''${tree##*/}/"
      missing=()
    done
  done
  substitute ${if locked then vendored else libraryVendor}/.cargo/config.toml \
    $out/.cargo/config.toml --subst-var-by vendor $out
''
