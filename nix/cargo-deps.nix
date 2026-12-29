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
  # The crates alone, copied so that they hold no store path. Nix gives a
  # source cut from a store path the references of that whole path, and with
  # any reference each crate would differ with every lock file it appears in.
  crates = pkgs.runCommand "${name}-crates" { } ''
    vendor=$out
    mkdir -p $vendor/${registry}
    ${lib.optionalString locked ''
      cp -RL ${vendored}/source-* $vendor/
      chmod -R u+w $vendor
    ''}
    for crate in ${libraryVendor}/${registry}/*; do
      [ -e "$vendor/${registry}/$(basename "$crate")" ] || cp -RL "$crate" "$vendor/${registry}/"
    done
    chmod -R u+w $vendor
    ${fixup}
  '';
in
pkgs.runCommand "${name}-sources" { passthru = { inherit crates; }; } ''
  mkdir -p $out/.cargo
  ln -s ${crates}/source-* $out/
  substitute ${if locked then vendored else libraryVendor}/.cargo/config.toml \
    $out/.cargo/config.toml --subst-var-by vendor ${crates}
''
