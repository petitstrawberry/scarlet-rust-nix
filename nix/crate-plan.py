"""Turn Cargo's unit graph into the plan that rust-package.nix builds.

Cargo resolves the workspace (versions, features, profiles, build scripts); each
unit of its graph becomes one derivation. The plan names sources relative to
the project, the vendored crates or the toolchain, so that a crate's derivation
does not depend on the project or the lock file it was reached from.
"""

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import tomllib
from pathlib import Path


def fail(message):
    sys.exit(f"crate-plan: {message}")


def run_json(command, cwd):
    result = subprocess.run(command, cwd=cwd, stdout=subprocess.PIPE)
    if result.returncode != 0:
        fail(f"{' '.join(command[:4])} failed")
    return json.loads(result.stdout)


# --- Cargo configuration ----------------------------------------------------


def parse_cfg_values(rustc, target):
    """rustc's cfg set of a target, as (name, value or None) pairs."""
    command = [rustc, "--print", "cfg"] + (["--target", target] if target else [])
    lines = subprocess.run(command, check=True, stdout=subprocess.PIPE, text=True).stdout
    values = []
    for line in lines.splitlines():
        name, sep, value = line.partition("=")
        values.append((name, json.loads(value) if sep else None))
    return values


def cfg_matches(expression, values):
    """Evaluate a `cfg(...)` expression of a Cargo configuration table."""
    tokens = re.findall(r'"[^"]*"|[A-Za-z_][A-Za-z0-9_]*|[(),=]', expression)
    position = 0

    def take(expected=None):
        nonlocal position
        token = tokens[position] if position < len(tokens) else None
        if token is None or (expected is not None and token != expected):
            fail(f"cannot parse {expression}")
        position += 1
        return token

    def peek():
        return tokens[position] if position < len(tokens) else None

    def predicate():
        name = take()
        if name in ("all", "any", "not") and peek() == "(":
            take("(")
            results = []
            while peek() != ")":
                results.append(predicate())
                if peek() == ",":
                    take(",")
            take(")")
            if name == "not":
                return not results[0]
            return all(results) if name == "all" else any(results)
        if peek() == "=":
            take("=")
            return (name, json.loads(take())) in values
        return name in ("true",) or (name, None) in values

    take("cfg")
    take("(")
    result = predicate()
    take(")")
    return result


def flag_list(value):
    return value.split() if isinstance(value, str) else list(value or [])


def target_settings(config, target, values):
    """The rustflags and linker Cargo applies to units of the target."""
    flags, linker = [], None
    for key, table in config.get("target", {}).items():
        applies = cfg_matches(key, values) if key.startswith("cfg(") else key == target
        if applies:
            flags += flag_list(table.get("rustflags"))
            linker = table.get("linker", linker)
    return flags or flag_list(config.get("build", {}).get("rustflags")), linker


def config_env(config, cwd, root):
    """The [env] table; a relative path as {"path": ...} from the project root."""
    env = {}
    for name, value in config.get("env", {}).items():
        relative = isinstance(value, dict) and value.get("relative")
        if isinstance(value, dict):
            value = value["value"]
        env[name] = {"path": config_path(name, value, cwd, root)} if relative else str(value)
    return env


def config_path(name, value, cwd, root):
    # Relative to the parent of the .cargo directory that sets it, and the
    # configuration nearest to the working directory wins.
    for directory in (cwd, *cwd.parents):
        for file in ("config.toml", "config"):
            path = directory / ".cargo" / file
            if path.is_file() and name in tomllib.loads(path.read_text()).get("env", {}):
                target = Path(os.path.normpath(directory / value))
                if target.is_relative_to(root):
                    return str(target.relative_to(root))
        if directory == root:
            break
    fail(f"[env] entry {name} is not a path of the project")


# --- Packages and their sources ---------------------------------------------


class Sources:
    def __init__(self, root, vendor, library):
        self.roots = [
            ("local", Path(root).resolve()),
            ("vendor", Path(vendor).resolve()),
            ("std", Path(library).resolve()),
        ]

    def locate(self, path):
        for kind, root in self.roots:
            if Path(path).is_relative_to(root):
                return kind, str(Path(path).relative_to(root))
        fail(f"{path} is in neither the project, its vendored crates nor the toolchain")


LITERAL = re.compile(r'"((?:\.\./)+[^"\n]*)"')


def outside_files(package_dir, root):
    """Files of the project that a package reads from outside its directory.

    A build script that walks up from its package may read anything in the
    project, which "." stands for.
    """
    script = package_dir / "build.rs"
    if script.exists():
        text = script.read_text(errors="replace")
        if "CARGO_MANIFEST_DIR" in text and re.search(r"\.(parent|ancestors)\(\)", text):
            return ["."]
    found = set()
    for source in package_dir.rglob("*.rs"):
        text = source.read_text(errors="replace")
        for literal in LITERAL.findall(text):
            # include!() and #[path] are relative to the file, build scripts
            # to the package.
            for base in (source.parent, package_dir):
                path = Path(os.path.normpath(base / literal))
                if (
                    path.exists()
                    and path.is_relative_to(root)
                    and path != root
                    and not path.is_relative_to(package_dir)
                    and not package_dir.is_relative_to(path)
                ):
                    found.add(str(path.relative_to(root)))
    return sorted(found)


def package_env(package):
    version = package["version"]
    core, _, _ = version.partition("+")
    numbers, _, pre = core.partition("-")
    major, minor, patch = (numbers.split(".") + ["", "", ""])[:3]
    return {
        "CARGO_PKG_NAME": package["name"],
        "CARGO_PKG_VERSION": version,
        "CARGO_PKG_VERSION_MAJOR": major,
        "CARGO_PKG_VERSION_MINOR": minor,
        "CARGO_PKG_VERSION_PATCH": patch,
        "CARGO_PKG_VERSION_PRE": pre,
        "CARGO_PKG_AUTHORS": ":".join(package.get("authors") or []),
        "CARGO_PKG_DESCRIPTION": package.get("description") or "",
        "CARGO_PKG_HOMEPAGE": package.get("homepage") or "",
        "CARGO_PKG_REPOSITORY": package.get("repository") or "",
        "CARGO_PKG_LICENSE": package.get("license") or "",
        "CARGO_PKG_LICENSE_FILE": package.get("license_file") or "",
        "CARGO_PKG_RUST_VERSION": package.get("rust_version") or "",
        "CARGO_PKG_README": package.get("readme") or "",
    }


def std_package(pkg_id, src_path):
    """The manifest of a standard library crate, which metadata leaves out."""
    directory = Path(src_path).parent
    while not (directory / "Cargo.toml").exists():
        directory = directory.parent
    manifest = tomllib.loads((directory / "Cargo.toml").read_text())["package"]
    version = manifest.get("version", "0.0.0")
    return {
        "name": manifest["name"],
        "version": version if isinstance(version, str) else "0.0.0",
        "links": manifest.get("links"),
        "manifest_path": str(directory / "Cargo.toml"),
        "source": None,
    }


# --- Units ------------------------------------------------------------------


def profile_args(profile, final, lto):
    args = []
    if profile["opt_level"] != "0":
        args += ["-C", f"opt-level={profile['opt_level']}"]
    if profile["panic"] != "unwind":
        args += ["-C", f"panic={profile['panic']}"]
    if lto in ("true", "fat", "thin"):
        if final:
            args += ["-C", "lto=thin" if lto == "thin" else "lto=fat"]
    else:
        if lto == "off":
            args += ["-C", "lto=off"]
        args += ["-C", "embed-bitcode=no"]
    if profile["codegen_units"]:
        args += ["-C", f"codegen-units={profile['codegen_units']}"]
    if profile["debuginfo"] not in (0, None, "none"):
        args += ["-C", f"debuginfo={profile['debuginfo']}"]
    # Cargo leaves out what opt-level already implies.
    optimized = profile["opt_level"] != "0"
    if profile["debug_assertions"] == optimized:
        args += ["-C", f"debug-assertions={'on' if optimized else 'off'}"]
    if profile["overflow_checks"] != profile["debug_assertions"]:
        args += ["-C", f"overflow-checks={'on' if profile['overflow_checks'] else 'off'}"]
    strip = profile["strip"]
    strip = strip.get("resolved", strip.get("deferred")) if isinstance(strip, dict) else strip
    if isinstance(strip, dict):
        args += ["-C", f"strip={strip['Named']}"]
    if profile["rpath"]:
        fail("rpath profiles are not supported")
    return args


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--cargo", required=True)
    parser.add_argument("--rustc", required=True)
    parser.add_argument("--root", required=True)
    parser.add_argument("--dir", required=True)
    parser.add_argument("--vendor", required=True)
    # The trees that the crates of --vendor link to, as NAME=PATH.
    parser.add_argument("--origin", action="append", default=[])
    parser.add_argument("--library", required=True)
    parser.add_argument("--target", required=True)
    parser.add_argument("--config", action="append", default=[])
    # Environment a project provides; a unit gets only what it can read of it.
    parser.add_argument("--env-name", action="append", default=[])
    parser.add_argument("cargo_args", nargs="*")
    options = parser.parse_args()

    root = Path(options.root).resolve()
    cwd = Path(os.path.normpath(root / options.dir))
    sources = Sources(root, options.vendor, options.library)
    configs = [arg for config in options.config for arg in ("--config", config)]
    unstable = ["-Z", "unstable-options"]

    graph = run_json([options.cargo, *configs, *options.cargo_args, *unstable, "--unit-graph"], cwd)
    config = run_json(
        [options.cargo, *configs, *unstable, "config", "get", "--format", "json"], cwd
    )
    locked = ["--locked"] if "--locked" in options.cargo_args else []
    metadata = run_json(
        [options.cargo, *configs, "metadata", "--format-version", "1", "--offline", *locked], cwd
    )
    packages = {package["id"]: package for package in metadata["packages"]}

    cfg = {None: parse_cfg_values(options.rustc, None),
           options.target: parse_cfg_values(options.rustc, options.target)}
    rustflags, linker = target_settings(config, options.target, cfg[options.target])
    units = graph["units"]
    lto = next((units[i]["profile"]["lto"] for i in graph["roots"]), "false")

    hashes, plan, trees = {}, [None] * len(units), {}

    def package_of(unit):
        package = packages.get(unit["pkg_id"])
        return package or std_package(unit["pkg_id"], unit["target"]["src_path"])

    configured = config_env(config, cwd, root)
    provided = sorted(set(options.env_name) | set(configured))
    texts = {}
    origins = [origin.split("=", 1) for origin in options.origin]

    def origin_of(package_dir):
        real = package_dir.resolve()
        for name, path in origins:
            if real.is_relative_to(path):
                return name
        fail(f"{package_dir} comes from none of the vendored trees")

    def reads_env(unit, unit_kind, package_dir):
        """The provided variables a unit may read.

        A build script with dependencies (cc, cmake) can read any of them
        there. Otherwise a variable has to be named in the package itself.
        """
        if unit_kind == "run":
            script = units[next(d["index"] for d in unit["dependencies"]
                                if units[d["index"]]["mode"] == "build")]
            if script["dependencies"]:
                return provided
        if not provided:
            return []
        if package_dir not in texts:
            texts[package_dir] = "\n".join(
                source.read_text(errors="replace") for source in package_dir.rglob("*.rs")
            )
        return [name for name in provided if name in texts[package_dir]]

    def unit_hash(index):
        """Identifies a unit by what Cargo resolved for it, not where it lies."""
        if index not in hashes:
            unit = units[index]
            package = package_of(unit)
            source = package.get("source") or "path"
            identity = [
                package["name"], package["version"], source,
                unit["target"]["name"], unit["target"]["kind"], unit["mode"],
                unit["platform"], unit["features"], unit["profile"],
                rustflags if unit["platform"] else [], lto,
                sorted((d["extern_crate_name"], unit_hash(d["index"])) for d in unit["dependencies"]),
            ]
            text = json.dumps(identity, sort_keys=True)
            hashes[index] = hashlib.sha256(text.encode()).hexdigest()[:16]
        return hashes[index]

    for index, unit in enumerate(units):
        package = package_of(unit)
        package_dir = Path(package["manifest_path"]).parent
        kind, directory = sources.locate(package_dir)
        target = unit["target"]
        unit_kind = {"custom-build": "build-script"}.get(target["kind"][0], target["kind"][0])
        if unit["mode"] == "run-custom-build":
            unit_kind = "run"
        elif unit["mode"] != "build":
            fail(f"unexpected unit mode {unit['mode']}")
        elif {"lib", "rlib"} & set(target["crate_types"]):
            unit_kind = "lib"
        elif unit_kind not in ("build-script", "bin", "proc-macro", "cdylib"):
            fail(f"{package['name']}: unsupported target kind {unit_kind}")
        final = unit_kind == "bin" or "cdylib" in target["crate_types"]
        host = unit["platform"] is None
        is_std = unit.get("is_std", False)

        if (kind, directory) not in trees:
            # Libraries' source trees are cut from the project; keep what they
            # read elsewhere in it.
            trees[kind, directory] = outside_files(package_dir, root) if kind == "local" else []

        args = profile_args(unit["profile"], final, lto)
        for feature in unit["features"]:
            args += ["--cfg", f'feature="{feature}"']
        crate_name = target["name"].replace("-", "_")
        crate_types = target["crate_types"]
        # An rlib serves dependents; Cargo builds the other types of a library
        # in the same unit.
        for crate_type in crate_types:
            args += ["--crate-type", crate_type]
        if unit_kind == "proc-macro":
            args += ["--extern", "proc_macro"]
        if is_std:
            args += ["-Z", "force-unstable-if-unmarked"]
        args += ["--cap-lints", "warn" if kind == "local" else "allow"]
        if not host:
            args += ["--target", options.target]
            if linker and final:
                args += ["-C", f"linker={linker}"]
            args += rustflags

        env = package_env(package)
        env["CARGO_CRATE_NAME"] = crate_name
        if unit_kind == "bin":
            env["CARGO_BIN_NAME"] = target["name"]
        script_env = {}
        if unit_kind == "run":
            platform_cfg = cfg[unit["platform"]]
            grouped = {}
            for name, value in platform_cfg + [("feature", f) for f in unit["features"]]:
                grouped.setdefault(name, []).append(value or "")
            for name, values in grouped.items():
                script_env["CARGO_CFG_" + name.upper().replace("-", "_")] = ",".join(values)
            script_env["CARGO_CFG_PANIC"] = unit["profile"]["panic"]
            for feature in unit["features"]:
                script_env["CARGO_FEATURE_" + feature.upper().replace("-", "_")] = "1"
            script_env.update({
                "OPT_LEVEL": unit["profile"]["opt_level"],
                "PROFILE": "debug" if unit["profile"]["name"] == "dev" else unit["profile"]["name"],
                "DEBUG": "true" if unit["profile"]["debuginfo"] not in (0, None, "none") else "false",
                "CARGO_ENCODED_RUSTFLAGS": "" if host else "\x1f".join(rustflags),
            })
            if package.get("links"):
                script_env["CARGO_MANIFEST_LINKS"] = package["links"]
            if linker and not host:
                script_env["RUSTC_LINKER"] = linker

        plan[index] = {
            "name": f"{package['name']}-{package['version'].replace('+', '-')}"
                    + {"lib": "", "run": "-build", "build-script": "-build-script"}.get(unit_kind, f"-{unit_kind}"),
            "kind": unit_kind,
            "source": {
                "kind": kind,
                "dir": directory,
                "files": trees[kind, directory],
                "origin": origin_of(package_dir) if kind == "vendor" else None,
            },
            "main": str(Path(target["src_path"]).relative_to(package_dir)),
            "crateName": crate_name,
            "target": target["name"],
            "edition": target["edition"],
            "host": host,
            "final": final,
            "readsEnv": reads_env(unit, unit_kind, package_dir),
            "links": package.get("links"),
            "hash": unit_hash(index),
            "args": args,
            "env": env,
            "scriptEnv": script_env,
            "deps": [
                {
                    "unit": dependency["index"],
                    "extern": dependency["extern_crate_name"],
                    "options": ",".join(
                        name for name in ("noprelude",) if dependency.get(name)
                    ),
                }
                for dependency in unit["dependencies"]
            ],
        }

    json.dump(
        {"units": plan, "roots": graph["roots"], "configEnv": configured},
        sys.stdout, indent=1, sort_keys=True,
    )


if __name__ == "__main__":
    main()
