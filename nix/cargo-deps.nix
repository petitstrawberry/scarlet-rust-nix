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
  # fetchCargoVendor keeps each Git source revision in its own directory, so a
  # lock may pin one crate at two revisions.
  vendored = pkgs.rustPlatform.fetchCargoVendor {
    inherit name hash;
    src = pkgs.runCommand "${name}-lock" { } "mkdir $out; cp ${lockFile} $out/Cargo.lock";
  };
in
pkgs.runCommand "${name}-sources" { } ''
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
  ${fixup}
  substitute ${if locked then vendored else libraryVendor}/.cargo/config.toml \
    $vendor/.cargo/config.toml --subst-var-by vendor $vendor
''
