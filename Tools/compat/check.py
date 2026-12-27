#!/usr/bin/env python3
"""Check the build products against the macOS 14 deployment floor, without a macOS 14.

CI builds on macOS 26 and this development Mac runs 27, so nothing that builds or tests here
runs the code on the release it promises to support. Most of what breaks there is caught by
the compiler, which refuses an API above the deployment target without `#available` and
weak-links what it allows. This script checks the parts the compiler does not see, from the
products and the SDK alone, so it runs on any build machine:

  a. minos       every Mach-O this package builds says `minos 14.0` in LC_BUILD_VERSION, and
                 every vendor binary in the products (Sparkle) says 14.0 or lower. `minos` is
                 the deployment target; `sdk` is the SDK it linked against and is
                 Tools/sdk-stamp.sh's business, not this check's.
  b. packages    no pinned dependency declares a macOS platform above the floor, and no binary
                 artifact (an xcframework) carries a higher minos. Availability macros a
                 dependency defines above the floor are listed: the compiler holds their use.
  c. linkage     every system library a product loads STRONGLY has SDK evidence that it exists
                 on the floor, and no symbol a product binds strongly is declared in the SDK
                 headers as introduced above the floor. Runtime lookups by name
                 (`NSClassFromString`, `dlopen`, class names the helpers resolve) are
                 cross-referenced with the recorded header dumps.
  d. sqlite      every SQL feature in a string literal under Sources/ is no newer than the
                 SQLite the floor ships, or is on the reasoned list of features the server
                 detects at runtime.

WHAT IT CANNOT SEE, stated so a green run is not read as more than it is: a Swift symbol's
availability (the compiler holds it, and a strong Swift import is only counted), a C or
Objective-C declaration Apple left unannotated, a selector sent through `perform` or
`responds(to:)`, and behavior that differs while the symbol exists. Only a run on macOS 14
settles those, which is what Tools/compat/kit.sh and the VM runner are for.

Usage:
    Tools/compat/check.py                         the debug products `swift build` made
    Tools/compat/check.py --include DIR_OR_FILE   also an app bundle or a helper build
    Tools/compat/check.py --bin-path DIR          products somewhere else (a kit, CI)
    Tools/compat/check.py --self-test             the parsers, on any OS, with no build

Exit status 1 on any failure; 2 on a usage error.
"""

import argparse
import concurrent.futures
import glob
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
FLOOR = (14, 0)

# The SQLite every macOS 14 release has at least: 3.38. The evidence is GRDB's own mapping of
# SQLite releases onto macOS releases, which it encodes as availability and the compiler
# enforces against this package's deployment target: the 3.38 JSON operators are
# `@available(macOS 13.2)` (GRDB/QueryInterface/SQL/SQLExpression.swift in the checkout).
# Measured on top of that: docs/SEARCH.md records a `contentless_delete` create (3.43)
# succeeding in a macOS 14.6.1 VM. The SDK's sqlite3.h marks the 3.43 C API
# (`sqlite3_stmt_explain`, `sqlite3_is_interrupted`) `macos(14.2)`, so only 14.2 and later
# promise 3.43. No recorded measurement names the exact version 14.0 ships.
SQLITE_FLOOR = (3, 38)

# When each SQL feature this server could plausibly use arrived, from SQLite's release history
# (sqlite.org/changes.html). Matched case-sensitively against string literals that read as
# SQL; functions are matched in either case.
SQL_FEATURES = [
    ((3, 24), "UPSERT", r"\bON\s+CONFLICT\b[^;]*?\bDO\b"),
    ((3, 25), "window function", r"\bOVER\s*\(|\bOVER\s+[a-z_]+\b|\bWINDOW\s+[a-z_]+\s+AS\b"),
    ((3, 25), "RENAME COLUMN", r"\bRENAME\s+COLUMN\b"),
    ((3, 30), "NULLS FIRST/LAST", r"\bNULLS\s+(?:FIRST|LAST)\b"),
    ((3, 30), "aggregate FILTER", r"\bFILTER\s*\(\s*WHERE\b"),
    ((3, 31), "generated column", r"\bGENERATED\s+ALWAYS\s+AS\b"),
    ((3, 32), "iif()", r"(?i)\biif\s*\("),
    ((3, 33), "UPDATE FROM", r"\bUPDATE\b[^;]*?\bSET\b[^;]*?\bFROM\b"),
    ((3, 35), "RETURNING", r"\bRETURNING\b"),
    ((3, 35), "DROP COLUMN", r"\bDROP\s+COLUMN\b"),
    ((3, 35), "MATERIALIZED CTE", r"\bAS\s+(?:NOT\s+)?MATERIALIZED\b"),
    ((3, 37), "STRICT table", r"\)\s*(?:WITHOUT\s+ROWID\s*,\s*)?STRICT\b"),
    ((3, 38), "-> / ->> operator", r"->>?"),
    ((3, 38), "unixepoch()", r"(?i)\bunixepoch\s*\("),
    ((3, 38), "built-in JSON", r"(?i)\bjson_[a-z_]+\s*\(|\bjson\s*\("),
    ((3, 38), "format()", r"(?i)\bformat\s*\("),
    ((3, 39), "RIGHT/FULL JOIN", r"\b(?:RIGHT|FULL)\s+(?:OUTER\s+)?JOIN\b"),
    ((3, 39), "IS DISTINCT FROM", r"\bIS\s+(?:NOT\s+)?DISTINCT\s+FROM\b"),
    ((3, 43), "contentless_delete", r"contentless_delete"),
    ((3, 43), "timediff()/octet_length()", r"(?i)\b(?:timediff|octet_length)\s*\("),
    ((3, 44), "concat()/string_agg()", r"(?i)\b(?:concat|concat_ws|string_agg)\s*\("),
    ((3, 45), "JSONB", r"(?i)\bjsonb(?:_[a-z_]+)?\s*\("),
    ((3, 47), "percentile/median", r"(?i)\b(?:median|percentile(?:_cont|_disc)?)\s*\("),
    ((3, 50), "unistr()", r"(?i)\bunistr\s*\("),
]

# A feature above SQLITE_FLOOR that the server uses ON PURPOSE, because it detects support at
# runtime and degrades rather than failing. Keyed by (feature, file); the reason is printed.
SQL_RUNTIME_DETECTED = {
    ("contentless_delete", "Sources/BBIMessage/SearchIndexStore.swift"):
        "the search index ATTEMPTS the create and reports itself unsupported when SQLite "
        "refuses it (`createSchema`), so a release below 3.43 loses indexed search, not the "
        "server",
}

# A literal reads as SQL when it carries one of these, upper case, as SQL in this tree is
# written. Without the gate, `concat(` in a Swift string or `->` in prose would count.
SQL_MARKER = re.compile(
    r"\b(?:SELECT|INSERT|UPDATE|DELETE|CREATE|ALTER|DROP|PRAGMA|VALUES|WHERE|JOIN|"
    r"ON CONFLICT|RETURNING|ORDER BY|GROUP BY|WITH RECURSIVE)\b")

# System libraries with no availability annotation anywhere in the SDK to read, each of which
# predates the floor by many releases. A library that is not here needs SDK evidence.
BASELINE_LIBRARIES = {
    "/usr/lib/libSystem.B.dylib": "the C library; every Mach-O links it",
    "/usr/lib/libobjc.A.dylib": "the Objective-C runtime",
    "/usr/lib/libc++.1.dylib": "the C++ standard library",
    "/usr/lib/libz.1.dylib": "zlib",
}

# Headers a /usr/lib library is declared by, where the name does not say.
LIBRARY_HEADERS = {
    "/usr/lib/libsqlite3.dylib": ["usr/include/sqlite3.h"],
    "/usr/lib/libcompression.dylib": ["usr/include/compression.h"],
}

# Mach-O files in the products that this package did not build. Their minos may be lower
# than the floor, never higher.
VENDOR_MARKERS = ("Sparkle.framework", "/Testing.framework/", "/XCTest.framework/",
                  "/XCTestCore.framework/", "/XCUIAutomation.framework/",
                  "/XCTAutomationSupport.framework/", "/XCTestSupport.framework/",
                  "/_Testing_", "lib_TestingInterop.dylib", "libXCTestSwiftSupport.dylib",
                  "libswiftCompatibility", "/compat-test-host")

LC_REQ_DYLD = 0x80000000
LOAD_COMMANDS = {
    0x0C: "load", 0x18 | LC_REQ_DYLD: "weak", 0x1F | LC_REQ_DYLD: "reexport",
    0x23 | LC_REQ_DYLD: "upward", 0x20: "lazy",
}
LC_RPATH = 0x1C | LC_REQ_DYLD
LC_BUILD_VERSION = 0x32
LC_VERSION_MIN_MACOSX = 0x24
PLATFORM_MACOS = 1
CPU_NAMES = {0x01000007: "x86_64", 0x0100000C: "arm64"}
LINKED_FILETYPES = {2: "executable", 6: "dylib", 8: "bundle"}


# ---------------------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------------------

class Report:
    """Counts failures and prints one line per finding, grouped under a heading."""

    def __init__(self):
        self.failures = 0

    def section(self, title):
        print(f"\n== {title}")

    def ok(self, text):
        print(f"  ok    {text}")

    def info(self, text):
        print(f"  info  {text}")

    def fail(self, text):
        self.failures += 1
        print(f"  FAIL  {text}")


def version_text(version):
    return ".".join(str(part) for part in version)


def parse_version(text):
    """`14`, `14.2`, `10_15` and `10.15.4` as a tuple of ints."""
    return tuple(int(part) for part in re.split(r"[._]", text.strip()) if part.isdigit())


def decode_packed(value):
    """LC_BUILD_VERSION packs a version as xxxx.yy.zz in one 32-bit word."""
    major, minor, patch = value >> 16, (value >> 8) & 0xFF, value & 0xFF
    return (major, minor, patch) if patch else (major, minor)


def run(args):
    return subprocess.run(args, capture_output=True, text=True, check=False)


def relative(path):
    return os.path.relpath(path, ROOT) if path.startswith(ROOT) else path


# ---------------------------------------------------------------------------------------
# Mach-O reading
#
# Parsed here rather than scraped from `otool` and `vtool`, whose output formats are not a
# contract, and so the self-test can run on Linux.
# ---------------------------------------------------------------------------------------

def macho_slices(data):
    """[(arch, offset)] for a thin or fat Mach-O, or [] for anything else."""
    if len(data) < 8:
        return []
    magic_be = struct.unpack(">I", data[:4])[0]
    if magic_be in (0xCAFEBABE, 0xCAFEBABF):
        count = struct.unpack(">I", data[4:8])[0]
        wide = magic_be == 0xCAFEBABF
        size = 32 if wide else 20
        slices = []
        for index in range(count):
            start = 8 + index * size
            cpu = struct.unpack(">I", data[start:start + 4])[0]
            if wide:
                offset = struct.unpack(">Q", data[start + 8:start + 16])[0]
            else:
                offset = struct.unpack(">I", data[start + 8:start + 12])[0]
            slices.append((CPU_NAMES.get(cpu, hex(cpu)), offset))
        return slices
    if struct.unpack("<I", data[:4])[0] == 0xFEEDFACF:
        cpu = struct.unpack("<I", data[4:8])[0]
        return [(CPU_NAMES.get(cpu, hex(cpu)), 0)]
    return []


def parse_slice(data, offset):
    """The load commands this check reads, for one 64-bit little-endian slice."""
    magic, _cpu, _sub, filetype, ncmds, _size, _flags = struct.unpack(
        "<IiiIIII", data[offset:offset + 28])
    if magic != 0xFEEDFACF:
        return None
    info = {"filetype": filetype, "build": [], "libraries": [], "rpaths": []}
    cursor = offset + 32
    for _ in range(ncmds):
        cmd, size = struct.unpack("<II", data[cursor:cursor + 8])
        if cmd == LC_BUILD_VERSION:
            platform, minos, sdk = struct.unpack("<III", data[cursor + 8:cursor + 20])
            info["build"].append((platform, decode_packed(minos), decode_packed(sdk)))
        elif cmd == LC_VERSION_MIN_MACOSX:
            version, sdk = struct.unpack("<II", data[cursor + 8:cursor + 16])
            info["build"].append((PLATFORM_MACOS, decode_packed(version), decode_packed(sdk)))
        elif cmd in LOAD_COMMANDS or cmd == LC_RPATH:
            name_offset = struct.unpack("<I", data[cursor + 8:cursor + 12])[0]
            raw = data[cursor + name_offset:cursor + size]
            name = raw.split(b"\0", 1)[0].decode("utf-8", "replace")
            if cmd == LC_RPATH:
                info["rpaths"].append(name)
            else:
                info["libraries"].append((name, LOAD_COMMANDS[cmd]))
        cursor += size
    return info


def read_macho(path):
    """{arch: slice info} for a linked Mach-O (executable, dylib, bundle), else None."""
    try:
        with open(path, "rb") as handle:
            data = handle.read()
    except OSError:
        return None
    slices = {}
    for arch, offset in macho_slices(data):
        info = parse_slice(data, offset)
        if info and info["filetype"] in LINKED_FILETYPES:
            slices[arch] = info
    return slices or None


def find_machos(paths):
    """Every linked Mach-O under the given files and directories, skipping debug symbols."""
    found = []
    for path in paths:
        if os.path.isfile(path):
            candidates = [path]
        else:
            candidates = []
            for directory, subdirs, files in os.walk(path):
                subdirs[:] = [name for name in subdirs
                              if not name.endswith((".dSYM", ".swiftmodule", ".build"))
                              and name != "ExecutableModules"]
                candidates += [os.path.join(directory, name) for name in files
                               if not name.endswith((".o", ".swiftmodule", ".json", ".plist"))]
        for candidate in candidates:
            if os.path.islink(candidate):
                continue
            slices = read_macho(candidate)
            if slices:
                found.append((candidate, slices))
    return sorted(found)


def is_vendor(path):
    return any(marker in path for marker in VENDOR_MARKERS)


# ---------------------------------------------------------------------------------------
# a. minos
# ---------------------------------------------------------------------------------------

def check_minos(report, machos):
    report.section(f"a. Deployment target (LC_BUILD_VERSION minos {version_text(FLOOR)})")
    own = vendor = 0
    before = report.failures
    for path, slices in machos:
        for arch, info in sorted(slices.items()):
            macos = [entry for entry in info["build"] if entry[0] == PLATFORM_MACOS]
            if not macos:
                report.fail(f"{relative(path)} [{arch}] carries no macOS build version")
                continue
            minos = macos[0][1]
            if is_vendor(path):
                vendor += 1
                if minos > FLOOR:
                    report.fail(f"{relative(path)} [{arch}] is a vendor binary with minos "
                                f"{version_text(minos)}, above the floor")
            else:
                own += 1
                if minos[:2] != FLOOR:
                    report.fail(f"{relative(path)} [{arch}] says minos {version_text(minos)}, "
                                f"not {version_text(FLOOR)}")
    if not machos:
        report.fail("no Mach-O found; build first (`swift build --build-tests`)")
    if report.failures == before:
        report.ok(f"{own} slice(s) this package built say {version_text(FLOOR)}; {vendor} vendor "
                  "slice(s) are at or below it")


# ---------------------------------------------------------------------------------------
# b. packages
# ---------------------------------------------------------------------------------------

MANIFEST_MACOS = re.compile(r"\.macOS\(\s*(?:\.v(\d+(?:_\d+)*)|\"(\d+(?:\.\d+)*)\")\s*\)")
MANIFEST_MACRO = re.compile(r"AvailabilityMacro=([^\"]+?):\s*macOS\s+(\d+(?:\.\d+)*)")


def manifest_floors(text):
    """The macOS versions a manifest's `platforms:` declares, and its availability macros."""
    declared = [parse_version(major or literal)
                for major, literal in MANIFEST_MACOS.findall(text)]
    macros = sorted({(name.strip(), parse_version(version))
                     for name, version in MANIFEST_MACRO.findall(text)})
    return declared, macros


def dump_platforms(directory, scratch):
    """The macOS versions SwiftPM evaluates a package's manifest to declare, or None.

    `--scratch-path` keeps the manifest cache out of the checkout, which would otherwise grow
    a `.build` of its own.
    """
    result = run(["swift", "package", "--scratch-path", scratch, "dump-package",
                  "--package-path", directory])
    if result.returncode != 0:
        return None
    platforms = json.loads(result.stdout).get("platforms") or []
    return [parse_version(entry["version"]) for entry in platforms
            if entry.get("platformName") == "macos"]


def check_packages(report, checkouts, artifacts):
    report.section("b. Dependencies (Package.resolved)")
    with open(os.path.join(ROOT, "Package.resolved"), encoding="utf-8") as handle:
        pins = json.load(handle)["pins"]
    scratch = tempfile.mkdtemp(prefix="bb-compat-manifests.")
    try:
        check_pins(report, pins, checkouts, scratch)
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
    check_artifacts(report, artifacts)


def pin_directory(pin, checkouts):
    name = pin["location"].rstrip("/").split("/")[-1].removesuffix(".git")
    return name, os.path.join(checkouts, name)


def check_pins(report, pins, checkouts, scratch):
    # Every manifest evaluated side by side, each with a scratch path of its own: one
    # `dump-package` is a fifth of a second of process start-up, and there is one per pin.
    def evaluate(pin):
        name, directory = pin_directory(pin, checkouts)
        if not glob.glob(os.path.join(directory, "Package*.swift")):
            return None
        return dump_platforms(directory, os.path.join(scratch, name))
    with concurrent.futures.ThreadPoolExecutor(max_workers=os.cpu_count() or 4) as pool:
        evaluations = list(pool.map(evaluate, pins))
    for position, pin in enumerate(pins):
        evaluated = evaluations[position]
        name, directory = pin_directory(pin, checkouts)
        version = pin["state"].get("version", pin["state"].get("revision", "?")[:8])
        manifests = sorted(glob.glob(os.path.join(directory, "Package*.swift")))
        if not manifests:
            report.fail(f"{name} {version}: no checkout at {relative(directory)}; "
                        "run `swift package resolve`")
            continue
        declared, macros = [], []
        for manifest in manifests:
            with open(manifest, encoding="utf-8", errors="replace") as handle:
                _, defined = manifest_floors(handle.read())
            macros += defined
        # The platforms come from SwiftPM's own evaluation of the manifest this toolchain
        # picks, because a manifest may compute them (swift-system declares macOS 26 only
        # under a define a package build does not set), and a regex cannot run Swift.
        if evaluated is None:
            report.fail(f"{name} {version}: `swift package dump-package` could not evaluate "
                        "its manifest")
            continue
        declared = evaluated
        top = max(declared) if declared else None
        above = sorted({(macro, version_value) for macro, version_value in macros
                        if version_value > FLOOR})
        line = f"{name} {version}: declares " + (
            f"macOS {version_text(top)}" if top else "no macOS platform")
        if top and top > FLOOR:
            report.fail(line + f", above the floor {version_text(FLOOR)}")
        else:
            report.ok(line)
        for macro, version_value in above:
            report.info(f"{name} gates `{macro}` at macOS {version_text(version_value)}; "
                        "the compiler requires `#available` to use it")


def check_artifacts(report, artifacts):
    plists = glob.glob(os.path.join(artifacts, "**", "*.xcframework", "Info.plist"),
                       recursive=True)
    for plist in sorted(plists):
        framework_dir = os.path.dirname(plist)
        machos = find_machos([framework_dir])
        worst = max((entry[1] for _, slices in machos for info in slices.values()
                     for entry in info["build"] if entry[0] == PLATFORM_MACOS), default=None)
        label = os.path.basename(framework_dir)
        if worst is None:
            report.fail(f"{label}: no macOS binary found inside {relative(framework_dir)}")
        elif worst > FLOOR:
            report.fail(f"{label}: a binary says minos {version_text(worst)}, above the floor")
        else:
            report.ok(f"{label} (binary target): highest minos {version_text(worst)} across "
                      f"{len(machos)} binaries")
    if not plists:
        report.info("no binary artifacts under .build/artifacts")


# ---------------------------------------------------------------------------------------
# c. linkage
# ---------------------------------------------------------------------------------------

# Every spelling of "introduced on macOS N" the SDK uses: the API_AVAILABLE family (whose
# deprecation forms also lead with the introduction), the old NS_ and __OSX_ macros, the
# clang attribute, and Swift's @available.
#
# Each pattern is paired with a literal it cannot match without, and the literal is tested
# first. These run over every declaration of every header a product links, most of which
# carry no annotation at all, and a substring test is far cheaper than a regex pass. That,
# with the `nm` and manifest reads below run side by side, took this script from 42 seconds
# to about 9 on the development Mac, with its output identical line for line. The gate runs
# it on every pull request, so its cost is a number to keep.
AVAILABILITY_PATTERNS = [
    ("macos", re.compile(r"\bmacosx?\s*\(\s*(\d+(?:[._]\d+)*)")),
    ("macOS", re.compile(r"\bmacOS\s*\(\s*(\d+(?:[._]\d+)*)")),
    ("_AVAILABLE",
     re.compile(r"\b(?:NS|CF|NS_CLASS|NS_ENUM)_AVAILABLE(?:_MAC)?\s*\(\s*(\d+(?:_\d+)*)")),
    ("_AVAILABLE_STARTING", re.compile(r"\b[A-Z]+_AVAILABLE_STARTING\s*\(\s*(\d+(?:[._]\d+)*)")),
    ("__OSX_AVAILABLE_",
     re.compile(r"\b__OSX_AVAILABLE_(?:STARTING|BUT_DEPRECATED)\s*\(\s*__MAC_(\d+(?:_\d+)*)")),
    ("__OSX_AVAILABLE", re.compile(r"\b__OSX_AVAILABLE\s*\(\s*(\d+(?:\.\d+)*)")),
    ("availability",
     re.compile(r"\bavailability\s*\(\s*macosx?\s*,\s*introduced\s*=\s*(\d+(?:[._]\d+)*)")),
    ("@available", re.compile(r"@available\([^)]*?\bmacOS\s+(\d+(?:\.\d+)*)")),
    ("@available", re.compile(r"@available\(\s*macOS\s*,\s*introduced:\s*(\d+(?:\.\d+)*)")),
]
NON_NAMES = {
    "API_AVAILABLE", "API_DEPRECATED", "API_UNAVAILABLE", "__API_AVAILABLE", "API_AVAILABLE_BEGIN",
    "API_DEPRECATED_WITH_REPLACEMENT", "NS_AVAILABLE", "NS_AVAILABLE_MAC", "NS_SWIFT_NAME",
    "NS_REFINED_FOR_SWIFT", "NS_SWIFT_UNAVAILABLE", "__attribute__", "availability", "macos",
    "macosx", "ios", "tvos", "watchos", "visionos", "xros", "macCatalyst", "driverkit",
    "bridgeos", "sizeof", "typeof", "void", "int", "char", "const", "unsigned", "signed",
    "long", "short", "float", "double", "struct", "enum", "union", "return", "if", "while",
    "NS_ENUM", "NS_OPTIONS", "CF_ENUM", "CF_OPTIONS", "NS_TYPED_ENUM", "NS_ERROR_ENUM",
    "__OSX_AVAILABLE", "__OSX_AVAILABLE_STARTING", "__IOS_AVAILABLE", "CF_SWIFT_NAME",
}


def availability_versions(text):
    """Every macOS introduction version a span of header or interface text states."""
    versions = []
    for required, pattern in AVAILABILITY_PATTERNS:
        if required not in text:
            continue
        for match in pattern.findall(text):
            version = parse_version(match)
            if version and 10 <= version[0] < 100:
                versions.append(version)
    return versions


def declared_names(chunk):
    """The C function, variable or Objective-C class a declaration chunk declares."""
    names = set()
    for name in re.findall(r"@interface\s+([A-Za-z_]\w*)\s*(?::|<|\{|\n|$)", chunk):
        names.add(("class", name))
    if "@interface" in chunk or "@protocol" in chunk:
        return names
    for name in re.findall(r"\b([A-Za-z_]\w*)\s*\(", chunk):
        if name not in NON_NAMES and not name.isupper() and not name.startswith("__"):
            names.add(("symbol", name))
            break
    for name in re.findall(
            r"\b([A-Za-z_]\w*)\s+(?:API_AVAILABLE|__API_AVAILABLE|API_DEPRECATED|NS_AVAILABLE|"
            r"__OSX_AVAILABLE)", chunk):
        if name not in NON_NAMES and not name.isupper():
            names.add(("symbol", name))
    return names


def newer_declarations(text, floor=FLOOR):
    """{(kind, name): version} for each declaration a header introduces above `floor`.

    A header is cut into declaration chunks at `;`, `@end` and the end of a comment, so an
    annotation belongs to the declaration it sits in. A region opened by
    `API_AVAILABLE_BEGIN(macos(N))` lends N to everything up to its `API_AVAILABLE_END`.
    """
    found = {}
    text = re.sub(r"//[^\n]*", "", text)
    regions = re.split(r"(API_AVAILABLE_BEGIN\s*\([^)]*\)\)|API_AVAILABLE_END)", text)
    region_version = None
    for piece in regions:
        if piece.startswith("API_AVAILABLE_BEGIN"):
            versions = availability_versions(piece)
            region_version = max(versions) if versions else None
            continue
        if piece.startswith("API_AVAILABLE_END"):
            region_version = None
            continue
        for chunk in re.split(r";|@end\b|\*/", piece):
            versions = availability_versions(chunk)
            if region_version:
                versions.append(region_version)
            if not versions:
                continue
            introduced = max(versions) if region_version else min(versions)
            if "API_UNAVAILABLE" in chunk and re.search(r"API_UNAVAILABLE\([^)]*macos", chunk):
                continue
            if introduced <= floor:
                continue
            for key in declared_names(chunk):
                found[key] = max(found.get(key, introduced), introduced)
    return found


def sdk_sources(sdk, library):
    """The headers and Swift interfaces in the SDK that describe a system library."""
    sources = []
    match = re.match(r"/System/Library/(?:Private)?Frameworks/([^/]+)\.framework/", library)
    if match:
        name = match.group(1)
        base = os.path.join(sdk, "System/Library/Frameworks", name + ".framework")
        sources += glob.glob(os.path.join(base, "**", "*.h"), recursive=True)
        sources += glob.glob(os.path.join(base, "**", "*.swiftinterface"), recursive=True)
    match = re.match(r"/usr/lib/swift/libswift_?(\w+)\.dylib", library)
    if match:
        module = match.group(1)
        module = {"Core": "Swift"}.get(module, module)
        if library.startswith("/usr/lib/swift/libswift_"):
            module = "_" + module
        for candidate in (os.path.join(sdk, "usr/lib/swift", module + ".swiftmodule"),
                          os.path.join(sdk, "System/Library/Frameworks", module + ".framework",
                                       "Modules", module + ".swiftmodule")):
            sources += glob.glob(os.path.join(candidate, "*.swiftinterface"))
    for header in LIBRARY_HEADERS.get(library, []):
        sources.append(os.path.join(sdk, header))
    return [path for path in sources if os.path.isfile(path)]


def undefined_symbols(path, arch):
    """[(symbol, library short name, weak)] the slice binds, from `nm -m -u`."""
    result = run(["nm", "-m", "-u", "-arch", arch, path])
    symbols = []
    for line in result.stdout.splitlines():
        match = re.search(r"\(undefined\)\s+(weak\s+)?external\s+(\S+)\s+\(from\s+([^)]+)\)",
                          line)
        if match:
            symbols.append((match.group(2), match.group(3), bool(match.group(1))))
    return symbols


def short_name(library):
    """The name `nm -m` prints for a library: the framework, or the dylib without suffixes."""
    match = re.search(r"/([^/]+)\.framework/", library)
    if match:
        return match.group(1)
    return os.path.basename(library).split(".")[0]


def check_linkage(report, machos, sdk):
    report.section("c. Apple framework linkage")
    libraries = {}
    for path, slices in machos:
        if is_vendor(path):
            continue
        for info in slices.values():
            for library, kind in info["libraries"]:
                if library.startswith("/"):
                    libraries.setdefault(library, set()).add(kind)

    sources_by_library = {}
    for library in sorted(libraries):
        kinds = libraries[library]
        strong = kinds - {"weak"}
        # Indexed whether weak or not, so the symbol pass below can count the guarded binds.
        sources = sdk_sources(sdk, library)
        sources_by_library[library] = sources
        if not strong:
            report.ok(f"{library}: weak only; dyld tolerates its absence")
            continue
        if library in BASELINE_LIBRARIES:
            report.ok(f"{library}: {BASELINE_LIBRARIES[library]}")
            continue
        earliest = None
        for source in sources:
            with open(source, encoding="utf-8", errors="replace") as handle:
                versions = availability_versions(handle.read())
            if versions:
                earliest = min([earliest, min(versions)] if earliest else [min(versions)])
        if earliest is None:
            report.fail(f"{library}: loaded strongly, and nothing in the SDK states when it "
                        "arrived. Weak-link it, or add it to BASELINE_LIBRARIES with the evidence")
        elif earliest > FLOOR:
            report.fail(f"{library}: loaded strongly, and its earliest SDK declaration is "
                        f"macOS {version_text(earliest)}, so it is absent on the floor")
        else:
            report.ok(f"{library}: SDK declarations from macOS {version_text(earliest)}")

    # Symbols: strong binds against declarations the SDK introduces above the floor.
    index = {}
    for library, sources in sources_by_library.items():
        found = {}
        for source in sources:
            if source.endswith(".swiftinterface"):
                continue
            with open(source, encoding="utf-8", errors="replace") as handle:
                found.update(newer_declarations(handle.read()))
        index[short_name(library)] = found

    strong_swift = guarded = 0
    offenders = {}
    checked = 0
    # One `nm` per slice, run side by side: each spends most of its time starting up, and
    # run one after another they were a quarter of this script's run time.
    slices_to_read = [(path, arch) for path, slices in machos if not is_vendor(path)
                      for arch in sorted(slices)]
    with concurrent.futures.ThreadPoolExecutor(max_workers=os.cpu_count() or 4) as pool:
        imports = list(pool.map(lambda pair: undefined_symbols(*pair), slices_to_read))
    for position, (path, _arch) in enumerate(slices_to_read):
        for symbol, origin, weak in imports[position]:
            checked += 1
            if symbol.startswith("_$s") or symbol.startswith("$s"):
                strong_swift += 0 if weak else 1
                continue
            newer = index.get(origin)
            if not newer:
                continue
            if symbol.startswith("_OBJC_CLASS_$_") or symbol.startswith("_OBJC_METACLASS_$_"):
                key = ("class", symbol.split("$_", 1)[1])
            else:
                key = ("symbol", symbol[1:] if symbol.startswith("_") else symbol)
            if key not in newer:
                continue
            if weak:
                guarded += 1
            else:
                offenders.setdefault((origin, key[1], newer[key]), set()).add(relative(path))
    for (origin, name, version), paths in sorted(offenders.items()):
        report.fail(f"{name} ({origin}) is declared from macOS {version_text(version)} and bound "
                    f"STRONGLY by {len(paths)} product(s), first {sorted(paths)[0]}: dyld aborts "
                    f"at launch on an earlier release")
    if checked == 0 and machos:
        report.fail("`nm -m -u` read no symbols; is the Xcode command line toolchain selected?")
    report.ok(f"{checked} symbol import(s) read; {guarded} bind(s) to a declaration above the "
              "floor are weak, as the compiler emits them")
    report.info(f"{strong_swift} strong Swift symbol import(s): availability is the compiler's to "
                "check, and this script cannot map a mangled name to its declaration")


def check_runtime_lookups(report):
    """Class names the code resolves at runtime, against the recorded header dumps."""
    report.section("c. Runtime lookups by name")
    releases = {}
    for directory in sorted(glob.glob(os.path.join(ROOT, "docs/headers/macos-*"))):
        release = os.path.basename(directory).removeprefix("macos-")
        present = {os.path.splitext(name)[0] for name in os.listdir(directory)
                   if name.endswith(".h")}
        missing = set()
        environment = os.path.join(directory, "environment.txt")
        if os.path.isfile(environment):
            with open(environment, encoding="utf-8") as handle:
                missing = {line.split()[1] for line in handle if line.startswith("missing ")}
        releases[release] = (present, missing)
    if not releases:
        report.info("no header dumps under docs/headers; nothing to cross-reference")
        return
    known = set().union(*(present | missing for present, missing in releases.values()))

    literals = {}
    calls = {"NSClassFromString / objc_getClass": 0, "dlopen": 0, "Bundle(path:)": 0,
             "responds(to:) / respondsToSelector": 0, "NSSelectorFromString": 0}
    patterns = {
        "NSClassFromString / objc_getClass": r"\b(?:NSClassFromString|objc_getClass|lookUpClass)\(",
        "dlopen": r"\bdlopen\(", "Bundle(path:)": r"\bBundle\(path:",
        "responds(to:) / respondsToSelector": r"responds\(to:|respondsToSelector",
        "NSSelectorFromString": r"\bNSSelectorFromString\(",
    }
    for base in ("Sources", "Helper"):
        for path in glob.glob(os.path.join(ROOT, base, "**", "*.*"), recursive=True):
            if not path.endswith((".swift", ".m", ".h")):
                continue
            with open(path, encoding="utf-8", errors="replace") as handle:
                text = handle.read()
            for label, pattern in patterns.items():
                calls[label] += len(re.findall(pattern, text))
            for name in re.findall(r"\"([A-Za-z_][A-Za-z0-9_.]*)\"", text):
                if name in known:
                    literals.setdefault(name, set()).add(relative(path))
    for label, count in calls.items():
        report.info(f"{count} call site(s) of {label}")
    floor_release = min(releases, key=parse_version)
    present, missing = releases[floor_release]
    absent = sorted(name for name in literals if name in missing)
    undumped = sorted(name for name in literals if name not in present and name not in missing)
    report.ok(f"{len(literals)} class name(s) the code spells match the header dumps; "
              f"{len(literals) - len(absent) - len(undumped)} are present on {floor_release}")
    for name in absent:
        report.info(f"{name} is absent on {floor_release}: every use must tolerate nil "
                    f"({sorted(literals[name])[0]})")
    for name in undumped:
        report.info(f"{name} has no header in the {floor_release} dump: not measured there")


# ---------------------------------------------------------------------------------------
# d. SQLite
# ---------------------------------------------------------------------------------------

def swift_string_literals(text):
    """[(line, contents)] for every string literal in Swift source, comments skipped."""
    literals = []
    index, line, length = 0, 1, len(text)
    while index < length:
        char = text[index]
        if text.startswith("//", index):
            end = text.find("\n", index)
            index = length if end < 0 else end
            continue
        if text.startswith("/*", index):
            end = text.find("*/", index + 2)
            end = length if end < 0 else end + 2
            line += text.count("\n", index, end)
            index = end
            continue
        if char == "\n":
            line += 1
            index += 1
            continue
        hashes = 0
        while index + hashes < length and text[index + hashes] == "#":
            hashes += 1
        quote_at = index + hashes
        if quote_at < length and text[quote_at] == '"':
            triple = text.startswith('"""', quote_at)
            opener = '"""' if triple else '"'
            closer = opener + "#" * hashes
            start = quote_at + len(opener)
            cursor = start
            while cursor < length:
                if text[cursor] == "\\" and hashes == 0:
                    cursor += 2
                    continue
                if text.startswith(closer, cursor):
                    break
                if text[cursor] == "\n" and not triple:
                    break
                cursor += 1
            literals.append((line, text[start:cursor]))
            line += text.count("\n", index, cursor)
            index = cursor + len(closer)
            continue
        index += max(hashes, 1)
    return literals


def sql_features(literal):
    """[(version, feature)] for each SQL feature a literal uses, if it reads as SQL."""
    if not SQL_MARKER.search(literal):
        return []
    return [(version, name) for version, name, pattern in SQL_FEATURES
            if re.search(pattern, literal)]


def check_sqlite(report):
    report.section(f"d. SQLite features against SQLite {version_text(SQLITE_FLOOR)} "
                   "(the macOS 14 floor)")
    seen = {}
    statements, files = 0, set()
    for path in sorted(glob.glob(os.path.join(ROOT, "Sources", "**", "*.swift"), recursive=True)):
        with open(path, encoding="utf-8", errors="replace") as handle:
            text = handle.read()
        for line, literal in swift_string_literals(text):
            if SQL_MARKER.search(literal):
                statements += 1
                files.add(path)
            for version, feature in sql_features(literal):
                seen.setdefault((version, feature), []).append(f"{relative(path)}:{line}")
    for (version, feature), places in sorted(seen.items()):
        if version <= SQLITE_FLOOR:
            report.ok(f"{feature} (SQLite {version_text(version)}): {len(places)} use(s)")
            continue
        unexplained = [place for place in places
                       if (feature, place.split(":")[0]) not in SQL_RUNTIME_DETECTED]
        for place in sorted({place.split(":")[0] for place in places} - {
                place.split(":")[0] for place in unexplained}):
            report.info(f"{feature} (SQLite {version_text(version)}) in {place}: "
                        f"{SQL_RUNTIME_DETECTED[(feature, place)]}")
        for place in unexplained:
            report.fail(f"{feature} needs SQLite {version_text(version)}, above the floor's "
                        f"{version_text(SQLITE_FLOOR)}: {place}")
    if statements == 0:
        report.fail("no SQL found under Sources/; the literal scanner is broken")
    else:
        report.info(f"{statements} string literal(s) read as SQL, in {len(files)} file(s); a "
                    "feature not listed above was not found in any of them")


# ---------------------------------------------------------------------------------------
# Self-test: the parsers, with no build, no SDK and no macOS.
# ---------------------------------------------------------------------------------------

def self_test():
    failures = []

    def expect(condition, message):
        if not condition:
            failures.append(message)

    header = """
    SQLITE_API int sqlite3_complete(const char *sql);
    API_AVAILABLE(macos(14.2), ios(17.2))
    SQLITE_API int sqlite3_is_interrupted(sqlite3*);
    API_AVAILABLE(macos(10.10), ios(8.2))
    SQLITE_API const char *sqlite3_errstr(int);
    API_AVAILABLE(macos(26.0)) @interface NSFancyThing : NSObject
    - (void)go;
    @end
    API_AVAILABLE(macos(15.0)) API_UNAVAILABLE(macos) void hidden(void);
    APPKIT_EXTERN NSString * const NSFancyKey API_AVAILABLE(macos(15.4));
    API_AVAILABLE_BEGIN(macos(15.0))
    void inRegion(int value);
    API_AVAILABLE_END
    """
    newer = newer_declarations(header)
    expect(("symbol", "sqlite3_is_interrupted") in newer, "missed a function above the floor")
    expect(newer.get(("symbol", "sqlite3_is_interrupted")) == (14, 2), "wrong introduction")
    expect(("symbol", "sqlite3_errstr") not in newer, "flagged a function below the floor")
    expect(("symbol", "sqlite3_complete") not in newer, "flagged an unannotated function")
    expect(("class", "NSFancyThing") in newer, "missed a class above the floor")
    expect(("symbol", "hidden") not in newer, "flagged a declaration unavailable on macOS")
    expect(("symbol", "NSFancyKey") in newer, "missed a constant above the floor")
    expect(("symbol", "inRegion") in newer, "missed a declaration inside a BEGIN region")
    expect(availability_versions("@available(macOS 10.15, iOS 13, *)") == [(10, 15)],
           "Swift @available not read")
    expect(availability_versions("@available(iOS 17.0, macOS 14.0, tvOS 17.0, *)") == [(14, 0)],
           "Swift @available with macOS after iOS not read")
    expect(availability_versions("NS_AVAILABLE_MAC(10_5)") == [(10, 5)], "NS_ macro not read")
    expect(availability_versions("IMAGEIO_AVAILABLE_STARTING(10.15, 13.0)") == [(10, 15)],
           "a framework's own STARTING macro not read")
    expect(availability_versions("__IOS_AVAILABLE(13.0)") == [], "an iOS version read as macOS")

    swift = 'let a = "SELECT x FROM t RETURNING id" // "DROP COLUMN in a comment"\n' \
            'let b = """\n  CREATE TABLE t (x) STRICT\n  """\nlet c = #"no "SQL" here"#\n' \
            'let d = "concat(" + "x"\n/* "RIGHT JOIN" */ let e = "\\(x) IS DISTINCT FROM y WHERE"'
    literals = swift_string_literals(swift)
    found = {name for _, literal in literals for _, name in sql_features(literal)}
    expect("RETURNING" in found, "RETURNING not found in a literal")
    expect("STRICT table" in found, "STRICT not found in a multi-line literal")
    expect("DROP COLUMN" not in found, "read SQL out of a line comment")
    expect("RIGHT/FULL JOIN" not in found, "read SQL out of a block comment")
    expect("concat()/string_agg()" not in found, "counted a literal that is not SQL")
    expect("IS DISTINCT FROM" in found, "missed a feature after an interpolation")
    expect(literals[1][0] == 2, f"multi-line literal reported on line {literals[1][0]}, not 2")

    thin = struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, 0, 2, 1, 24, 0, 0)
    thin += struct.pack("<IIIIII", LC_BUILD_VERSION, 24, PLATFORM_MACOS,
                        (14 << 16), (27 << 16) | (2 << 8), 0)
    slices = macho_slices(thin)
    expect(slices == [("arm64", 0)], f"thin header read as {slices}")
    info = parse_slice(thin, 0)
    expect(info and info["build"] == [(PLATFORM_MACOS, (14, 0), (27, 2))],
           f"LC_BUILD_VERSION read as {info and info['build']}")
    declared, macros = manifest_floors(
        'platforms: [.macOS(.v14)], .enableExperimentalFeature("AvailabilityMacro=x 1.0:macOS 15.0")')
    expect(declared == [(14,)], f"platforms read as {declared}")
    expect(macros == [("x 1.0", (15, 0))], f"macros read as {macros}")

    for failure in failures:
        print(f"FAIL  {failure}")
    print(f"self-test: {'ok' if not failures else f'{len(failures)} failure(s)'}")
    return 1 if failures else 0


# ---------------------------------------------------------------------------------------

def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--bin-path", help="products directory (default: swift build --show-bin-path)")
    parser.add_argument("--include", action="append", default=[],
                        help="another file or directory of Mach-Os (an app bundle, a helper build)")
    parser.add_argument("--checkouts", default=os.path.join(ROOT, ".build", "checkouts"))
    parser.add_argument("--artifacts", default=os.path.join(ROOT, ".build", "artifacts"))
    parser.add_argument("--sdk", help="macOS SDK (default: xcrun --show-sdk-path)")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()

    if args.self_test:
        return self_test()

    bin_path = args.bin_path
    if not bin_path:
        result = run(["swift", "build", "--package-path", ROOT, "--show-bin-path"])
        bin_path = result.stdout.strip()
    if not bin_path or not os.path.isdir(bin_path):
        print(f"error: no products directory at '{bin_path}'; build first", file=sys.stderr)
        return 2
    sdk = args.sdk or run(["xcrun", "--sdk", "macosx", "--show-sdk-path"]).stdout.strip()
    if not os.path.isdir(sdk):
        print(f"error: no macOS SDK at '{sdk}'", file=sys.stderr)
        return 2

    report = Report()
    print(f"Floor: macOS {version_text(FLOOR)}.  Products: {relative(bin_path)}.  SDK: {sdk}")
    machos = find_machos([bin_path] + args.include)
    check_minos(report, machos)
    check_packages(report, args.checkouts, args.artifacts)
    check_linkage(report, machos, sdk)
    check_runtime_lookups(report)
    check_sqlite(report)

    print(f"\n{len(machos)} Mach-O file(s) read. "
          + ("All checks passed." if report.failures == 0 else f"{report.failures} failure(s)."))
    print("Not checkable here: Swift symbol availability beyond the compiler's, unannotated SDK "
          "declarations, selectors sent by name, and behavior. Run the kit on macOS 14 for those.")
    return 1 if report.failures else 0


if __name__ == "__main__":
    sys.exit(main())
