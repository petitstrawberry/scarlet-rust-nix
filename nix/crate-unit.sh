# Builds one unit of crate-plan.py's plan: runs rustc on a crate, or a crate's
# build script. The attributes come from rust-package.nix.
set -euo pipefail

# rustc takes a job token per extra codegen thread; hand out the cores Nix
# gave this build.
mkfifo "$TMPDIR/jobserver"
exec 8<>"$TMPDIR/jobserver"
for ((i = 1; i < NIX_BUILD_CORES; i++)); do printf + >&8; done
export CARGO_MAKEFLAGS="-j$NIX_BUILD_CORES --jobserver-auth=fifo:$TMPDIR/jobserver"

export CARGO_MANIFEST_DIR=$crateDir
export CARGO_MANIFEST_PATH=$crateDir/Cargo.toml
export HOME=$TMPDIR

# As deep as in Cargo's target directory: build scripts look for and write to
# the directories above it.
outDir=target/release/build/crate/out

if [ "$unitKind" = run ]; then
  mkdir -p "$out/$outDir"
  export OUT_DIR=$out/$outDir TARGET=$unitTarget HOST=$hostTriple NUM_JOBS=$NIX_BUILD_CORES
  export MAKEFLAGS=$CARGO_MAKEFLAGS
  # Metadata of the `links` packages this one depends on.
  while read -r links dir; do
    [ -n "$links" ] || continue
    while IFS= read -r line; do
      name=DEP_${links}_${line%%=*}
      name=${name^^}
      export "${name//-/_}=${line#*=}"
    done < "$dir/metadata"
  done <<< "$linkedScripts"
  cd "$crateDir"
  "$buildScript/bin/build-script" > "$TMPDIR/stdout" || { cat "$TMPDIR/stdout"; exit 1; }
  touch "$out"/{metadata,rustc-args,rustc-env,search-args,link-args}
  while IFS= read -r line; do
    case $line in
      cargo::metadata=*) echo "${line#cargo::metadata=}" >> "$out/metadata"; continue ;;
      cargo::error=*) echo "error: ${line#cargo::error=}" >&2; exit 1 ;;
      cargo::*=*) line=${line#cargo::} known=1 ;;
      cargo:*=*) line=${line#cargo:} known= ;;
      *) continue ;;
    esac
    value=${line#*=}
    case ${line%%=*} in
      rustc-cfg) printf '%s\n' --cfg "$value" >> "$out/rustc-args" ;;
      rustc-link-lib) printf '%s\n' -l "$value" >> "$out/rustc-args" ;;
      rustc-link-search) printf '%s\n' -L "$value" >> "$out/search-args" ;;
      rustc-flags)
        read -ra flags <<< "$value"
        for ((i = 0; i < ${#flags[@]}; i++)); do
          flag=${flags[i]:0:2} argument=${flags[i]:2}
          [ -n "$argument" ] || argument=${flags[++i]}
          case $flag in
            -l) printf '%s\n' -l "$argument" >> "$out/rustc-args" ;;
            -L) printf '%s\n' -L "$argument" >> "$out/search-args" ;;
            *) echo "unsupported rustc-flags: $value" >&2; exit 1 ;;
          esac
        done ;;
      rustc-env) echo "$value" >> "$out/rustc-env" ;;
      rustc-link-arg) echo "* $value" >> "$out/link-args" ;;
      rustc-link-arg-bins) echo "bin $value" >> "$out/link-args" ;;
      rustc-link-arg-bin) echo "bin:${value%%=*} ${value#*=}" >> "$out/link-args" ;;
      rustc-link-arg-cdylib | rustc-cdylib-link-arg) echo "cdylib $value" >> "$out/link-args" ;;
      warning) echo "warning: $value" ;;
      rustc-check-cfg | rerun-if-changed | rerun-if-env-changed) ;;
      rustc-link-arg-*) ;; # tests, examples and benches
      *)
        [ -z "$known" ] || { echo "unsupported directive: $line" >&2; exit 1; }
        echo "$line" >> "$out/metadata" ;;
    esac
  done < "$TMPDIR/stdout"
  exit 0
fi

args=()
while IFS= read -r arg; do [ -z "$arg" ] || args+=("$arg"); done <<< "$rustcFlags"
if [ -n "$scriptOutput" ]; then
  export OUT_DIR=$scriptOutput/$outDir
  mapfile -t more < "$scriptOutput/rustc-args"
  args+=("${more[@]}")
  while IFS= read -r line; do export "${line?}"; done < "$scriptOutput/rustc-env"
  args+=("--remap-path-prefix=$scriptOutput=/cargo/build/$crateName")
  if [ -n "$final" ]; then
    while read -r scope value; do
      case $scope in
        '*' | "$unitKind" | "$unitKind:$targetName") args+=(-C "link-arg=$value") ;;
      esac
    done < "$scriptOutput/link-args"
  fi
fi
for script in $nativeScripts; do
  mapfile -t more < "$script/search-args"
  args+=("${more[@]}")
done

case $unitKind in
  bin | build-script) directory=$out/bin ;;
  *) directory=$out/lib ;;
esac
mkdir -p "$directory"
eval "$preBuild"
eval "extra=($extraRustcArgs)"
cd "$crateRoot"
rustc --crate-name "$crateName" --edition="$edition" "$crateDir/$main" \
  --emit=link --out-dir "$directory" -C metadata="$unitHash" \
  -Z unstable-options -Z remap-path-scope=all "${args[@]}" "${extra[@]}"

# rustc names binaries after the crate.
case $unitKind in
  bin) [ "$crateName" = "$targetName" ] || mv "$directory/$crateName" "$directory/$targetName" ;;
  build-script) mv "$directory/$crateName" "$directory/build-script" ;;
esac
