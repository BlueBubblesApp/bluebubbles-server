#!/usr/bin/env python3
"""Build a compatibility kit: the test products, and everything they need, in one directory.

A kit is what lets the code built on one Mac be tested on another that has no matching Xcode:
a macOS 14 or 15 CI runner, an Intel runner, or a VM with no Xcode at all. It holds

    products/   the debug products and test bundles `swift build --build-tests` made, plus
                the testing runtime copied out of the build machine's Xcode
    run.sh      the runner (Tools/compat/run-kit.sh), which needs only a stock macOS
    os-dependent-bundles.txt
                the bundles `run.sh --os-dependent` runs, each with the reason it is one
    KIT.txt     provenance: commit, toolchain, SDK, slice, the source root the tests read

WHY THE RUNTIME IS COPIED. A SwiftPM test bundle names `XCTest.framework`, `Testing.framework`
and `libXCTestSwiftSupport.dylib` by `@rpath`, and carries no rpath that finds them: `swift test`
supplies them through the environment from the selected Xcode, and the Swift Testing helper it
runs ships only as arm64 inside that same Xcode. So a bundle copied anywhere else cannot load.
Every test bundle does carry `@loader_path/../../..`, the directory holding the bundle, and every
product carries `@loader_path`, so a library placed beside them is found by the binary's own
load commands with no environment at all. This copies, into `products/`, every `@rpath`
library the products name strongly and do not already contain, followed through the copies'
own dependencies: the testing frameworks, and the Swift back-deployment libraries
(`libswiftCompatibilitySpan.dylib`) that macOS 14 and 15 do not have. On macOS 26 and later
`/usr/lib/swift`, which every product lists first, still wins for the latter.

WHY THE SOURCE ROOT MATTERS. Tests find the checkout through `#filePath`, which the compiler
writes as an absolute path, and `Repository.root` stops the run when no `Package.swift` is
there. The kit records the root it was built from; the target needs the same tree at the same
path. CI gets that for free, because every hosted macOS runner checks out to the same
workspace path. A VM does not, so `--source-root` builds from a copy of the tracked files at a
path every Mac has (`/Users/Shared/...`), and `--bundle-source` puts that copy in the kit.

Usage:
    Tools/compat/kit.py --out DIR                       build, then assemble the kit
    Tools/compat/kit.py --out DIR --arch x86_64         the Intel slice (runs under Rosetta)
    Tools/compat/kit.py --out DIR --skip-build          assemble from an existing build
    Tools/compat/kit.py --out DIR --source-root /Users/Shared/bluebubbles-compat/src \\
        --scratch-path /Users/Shared/bluebubbles-compat/build --bundle-source

Builds with the gate's strict flags, so the kit tests what the gate compiles.
"""

import argparse
import datetime
import os
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import check  # noqa: E402  (the Mach-O reader lives there)

ROOT = check.ROOT
HERE = os.path.dirname(os.path.abspath(__file__))
STRICT = ["-Xswiftc", "-warnings-as-errors", "-Xswiftc", "-Wwarning",
          "-Xswiftc", "DeprecatedDeclaration"]
# Top-level entries of the products directory a test run needs. Everything else there is
# build intermediates: object files, module interfaces, debug maps.
PRODUCT_SUFFIXES = (".xctest", ".bundle", ".framework", ".app", ".xpc")


def say(text):
    print(f"==> {text}", flush=True)


def die(text):
    print(f"error: {text}", file=sys.stderr)
    sys.exit(1)


def output(args, cwd=None):
    result = subprocess.run(args, capture_output=True, text=True, cwd=cwd, check=False)
    if result.returncode != 0:
        die(f"{' '.join(args)} failed:\n{result.stderr.strip()}")
    return result.stdout.strip()


def tracked_files(root):
    """Every file git would hand a clone of the working tree: tracked, and untracked but not ignored."""
    listing = output(["git", "-C", root, "ls-files", "-z", "--cached", "--others",
                      "--exclude-standard"])
    return sorted({name for name in listing.split("\0")
                   if name and os.path.isfile(os.path.join(root, name))})


def sync_source(destination):
    """Mirror the working tree's files into DESTINATION, keeping mtimes so a rebuild is incremental."""
    files = tracked_files(ROOT)
    wanted = set(files)
    os.makedirs(destination, exist_ok=True)
    for directory, subdirs, names in os.walk(destination, topdown=True):
        subdirs[:] = [name for name in subdirs if name != ".build"]
        for name in names:
            path = os.path.join(directory, name)
            if os.path.relpath(path, destination) not in wanted:
                os.remove(path)
    copied = 0
    for name in files:
        source, target = os.path.join(ROOT, name), os.path.join(destination, name)
        stat = os.stat(source)
        if os.path.exists(target):
            have = os.stat(target)
            if have.st_size == stat.st_size and int(have.st_mtime) == int(stat.st_mtime):
                continue
        os.makedirs(os.path.dirname(target), exist_ok=True)
        shutil.copy2(source, target)
        copied += 1
    say(f"Source root {destination}: {len(files)} files, {copied} copied")


def build(package, scratch, arch, build_system, skip):
    common = ["--package-path", package]
    if build_system:
        common += ["--build-system", build_system]
    if scratch:
        common += ["--scratch-path", scratch]
    if arch:
        common += ["--arch", arch]
    if not skip:
        say(f"Building the test products ({arch or 'host slice'}) with the gate's strict flags")
        result = subprocess.run(["swift", "build", *common, "--build-tests", *STRICT], check=False)
        if result.returncode != 0:
            die("swift build failed")
    return output(["swift", "build", *common, "--show-bin-path"])


def os_dependent_bundles():
    """The bundle names `os-dependent-bundles.txt` lists, in its order."""
    names = []
    with open(os.path.join(HERE, "os-dependent-bundles.txt"), encoding="utf-8") as handle:
        for line in handle:
            line = line.split("#", 1)[0].strip()
            if line:
                names.append(line.split()[0])
    return names


def copy_products(bin_path, products):
    if os.path.exists(products):
        shutil.rmtree(products)
    os.makedirs(products)
    count = 0
    for name in sorted(os.listdir(bin_path)):
        source = os.path.join(bin_path, name)
        if os.path.isdir(source) and not os.path.islink(source):
            if name.endswith(PRODUCT_SUFFIXES) or name == "PackageFrameworks":
                shutil.copytree(source, os.path.join(products, name), symlinks=True,
                                ignore=shutil.ignore_patterns("*.dSYM"))
                count += 1
        elif os.path.isfile(source) and check.read_macho(source):
            shutil.copy2(source, os.path.join(products, name))
            count += 1
    say(f"Copied {count} products from {bin_path}")


def runtime_search_path():
    """Where the selected Xcode keeps the libraries a test bundle and a product name by @rpath."""
    platform = output(["xcrun", "--sdk", "macosx", "--show-sdk-platform-path"])
    toolchain = os.path.dirname(os.path.dirname(output(["xcrun", "--find", "swift"])))
    developer = os.path.join(platform, "Developer")
    directories = [os.path.join(developer, "Library", "Frameworks"),
                   os.path.join(developer, "Library", "PrivateFrameworks"),
                   os.path.join(developer, "usr", "lib")]
    lib = os.path.join(toolchain, "lib")
    directories += sorted(os.path.join(lib, name, "macosx") for name in os.listdir(lib)
                          if name.startswith("swift-"))
    directories.append(os.path.join(lib, "swift", "macosx"))
    return [directory for directory in directories if os.path.isdir(directory)]


def embed_runtime(products):
    """Copy every strongly named, missing @rpath library into PRODUCTS, to a fixed point."""
    search = runtime_search_path()
    copied, skipped_weak = [], set()
    pending = [path for path, _ in check.find_machos([products])]
    seen = set()
    while pending:
        path = pending.pop()
        if path in seen:
            continue
        seen.add(path)
        slices = check.read_macho(path) or {}
        for info in slices.values():
            for library, kind in info["libraries"]:
                if not library.startswith("@rpath/"):
                    continue
                top = library[len("@rpath/"):].split("/")[0]
                if os.path.exists(os.path.join(products, top)):
                    continue
                source = next((os.path.join(directory, top) for directory in search
                               if os.path.exists(os.path.join(directory, top))), None)
                if source is None:
                    if kind == "weak":
                        skipped_weak.add(top)
                        continue
                    die(f"{os.path.relpath(path, products)} needs {library}, and neither the "
                        "products nor the selected Xcode has it")
                target = os.path.join(products, top)
                if os.path.isdir(source):
                    shutil.copytree(source, target, symlinks=True)
                else:
                    shutil.copy2(source, target)
                copied.append(top)
                pending += [found for found, _ in check.find_machos([target])]
    for name in sorted(copied):
        say(f"Embedded {name}")
    for name in sorted(skipped_weak):
        say(f"Left out {name}: weakly linked, and not in this Xcode's testing runtime")
    return sorted(copied)


def build_host(kit):
    target = check.version_text(check.FLOOR)
    host = os.path.join(kit, "products", "compat-test-host")
    output(["xcrun", "clang", "-arch", "arm64", "-arch", "x86_64",
            f"-mmacosx-version-min={target}", "-O2", "-Wall", "-Werror",
            os.path.join(HERE, "test-host.c"), "-o", host])
    say("Built compat-test-host (arm64 and x86_64)")


def slices_of(path):
    return sorted((check.read_macho(path) or {}).keys())


def write_provenance(kit, source_root, bin_path, embedded, bundles):
    commit = subprocess.run(["git", "-C", ROOT, "rev-parse", "--short", "HEAD"],
                            capture_output=True, text=True, check=False).stdout.strip()
    dirty = subprocess.run(["git", "-C", ROOT, "diff", "--quiet", "HEAD"], check=False).returncode
    server = os.path.join(kit, "products", "bluebubbles-server")
    lines = [
        "# Written by Tools/compat/kit.py. Do not edit; run.sh reads it.",
        "",
        f"commit          {commit or 'unknown'}{'+dirty' if dirty else ''}",
        f"built           {datetime.datetime.now(datetime.timezone.utc):%Y-%m-%dT%H:%M:%SZ}",
        f"built_on        macOS {output(['sw_vers', '-productVersion'])} "
        f"({output(['sw_vers', '-buildVersion'])}), {os.uname().machine}",
        f"xcode           {' '.join(output(['xcodebuild', '-version']).splitlines())}",
        f"swift           {output(['swift', '--version']).splitlines()[0]}",
        f"sdk             {output(['xcrun', '--sdk', 'macosx', '--show-sdk-version'])}",
        f"floor           {check.version_text(check.FLOOR)}",
        f"slices          {' '.join(slices_of(server)) if os.path.exists(server) else '-'}",
        f"source_root     {source_root}",
        f"bin_path        {bin_path}",
        f"embedded        {' '.join(embedded) or '-'}",
        f"test_bundles    {len(bundles)}",
    ]
    with open(os.path.join(kit, "KIT.txt"), "w", encoding="utf-8") as handle:
        handle.write("\n".join(lines) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--out", required=True, help="the kit directory (replaced)")
    parser.add_argument("--arch", choices=["arm64", "x86_64"], help="slice to build (default: host)")
    parser.add_argument("--source-root", help="build from a copy of the tree at this absolute path")
    parser.add_argument("--scratch-path", help="SwiftPM scratch path for the build")
    parser.add_argument("--bundle-source", action="store_true",
                        help="put the source root in the kit as src/, for a target with no checkout")
    parser.add_argument("--build-system", choices=["native", "swiftbuild"],
                        help="SwiftPM build system (default: the toolchain's own)")
    parser.add_argument("--skip-build", action="store_true")
    args = parser.parse_args()

    kit = os.path.abspath(args.out)
    package = ROOT
    if args.source_root:
        package = os.path.abspath(args.source_root)
        if package == ROOT or ROOT.startswith(package + os.sep) or kit.startswith(package + os.sep):
            die("--source-root must be a directory of its own, outside the checkout and the kit")
        sync_source(package)
    elif args.bundle_source:
        die("--bundle-source needs --source-root: the checkout's own path does not exist elsewhere")

    bin_path = build(package, args.scratch_path, args.arch, args.build_system, args.skip_build)
    products = os.path.join(kit, "products")
    os.makedirs(kit, exist_ok=True)
    copy_products(bin_path, products)
    bundles = sorted(name for name in os.listdir(products) if name.endswith(".xctest"))
    if not bundles:
        die(f"no test bundles in {bin_path}; was it built with --build-tests?")
    # The OS-dependent subset (`run.sh --os-dependent`, the VM default) names bundles, so a
    # renamed or removed bundle would leave the subset quietly smaller. Refused here instead.
    subset = os_dependent_bundles()
    missing = sorted(name for name in subset if name + ".xctest" not in bundles)
    if missing:
        die(f"os-dependent-bundles.txt names {', '.join(missing)}, which this build has no "
            "bundle for; rename or remove the line")
    embedded = embed_runtime(products)
    build_host(kit)
    shutil.copy2(os.path.join(HERE, "run-kit.sh"), os.path.join(kit, "run.sh"))
    os.chmod(os.path.join(kit, "run.sh"), 0o755)
    shutil.copy2(os.path.join(HERE, "os-dependent-bundles.txt"),
                 os.path.join(kit, "os-dependent-bundles.txt"))
    if args.bundle_source:
        target = os.path.join(kit, "src")
        if os.path.exists(target):
            shutil.rmtree(target)
        shutil.copytree(package, target, symlinks=True, ignore=shutil.ignore_patterns(".build"))
        say(f"Bundled the source root as src/ (restore it at {package} on the target)")
    write_provenance(kit, package, bin_path, embedded, bundles)
    say(f"Kit ready: {kit} ({len(bundles)} test bundles). On the target: {kit}/run.sh --help")


if __name__ == "__main__":
    main()
