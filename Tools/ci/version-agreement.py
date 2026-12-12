#!/usr/bin/env python3
"""Every spelling of the macOS deployment floor agrees with `Package.swift`, and the CI Xcode
is spelled in one place.

    python3 Tools/ci/version-agreement.py               # one line per disagreement
    python3 Tools/ci/version-agreement.py --self-test   # break a copy of each spelling

THE FLOOR. `Package.swift` declares it (`.macOS(.v14)`) and is the source. A few files cannot
read the manifest and spell it again: SwiftLint's configuration, the app's `Info.plist`, the
static compatibility check, the two out-of-tree tool packages, and the appcast's default
`minimumSystemVersion`. Each is a row in SPELLINGS with the pattern that finds it, and each
must be found exactly once and agree. A spelling the pattern no longer finds fails too, so
moving one cannot quietly retire its check. What already derives the floor is not listed:
`Tools/sdk-stamp.sh` asks `swift package dump-package`, and `Tools/compat/kit.py` reads
`check.py`'s `FLOOR`.

THE XCODE. Each hosted image's Xcode is declared in `.github/actions/select-xcode/action.yml`,
and `Tools/ci/workflow-policy.py` refuses an Xcode path anywhere else under `.github/`. This
refuses one in the documentation and the scripts, where a second copy of the version would go
stale the day the action moves. The Swift version is `.swift-version`, which the action reads
at run time and `ToolchainFloorTests` holds inside `swift test`; nothing here repeats it.

Standard library only, and no subprocess, so the pre-commit hook and the gate's Linux job can
run it in well under a second.
"""

import argparse
import os
import re
import shutil
import sys
import tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))

MANIFEST = "Package.swift"
MANIFEST_FLOOR = re.compile(r"platforms:\s*\[[^\]]*?\.macOS\(\.v(\d+)(?:_(\d+))?\)", re.S)

# (path, pattern whose groups are the major and minor, what the spelling is for)
SPELLINGS = [
    (".swiftlint.yml", r'macOS_deployment_target:\s*"(\d+)\.(\d+)"',
     "SwiftLint's `deployment_target` rule"),
    ("Packaging/Info.plist",
     r"<key>LSMinimumSystemVersion</key>\s*<string>(\d+)\.(\d+)</string>",
     "the app's LSMinimumSystemVersion"),
    ("Tools/compat/check.py", r"^FLOOR = \((\d+), (\d+)\)",
     "the static compatibility check's floor"),
    ("Tools/observation-probe/Package.swift", r"platforms:\s*\[\.macOS\(\.v(\d+)()\)\]",
     "the observation probe's platform"),
    ("Tools/send-probe/Package.swift", r"platforms:\s*\[\.macOS\(\.v(\d+)()\)\]",
     "the send probe's platform"),
    ("Sources/BBUpdates/Appcast.swift", r'minimumSystemVersion: String = "(\d+)\.(\d+)"',
     "an appcast item's default minimumSystemVersion"),
    ("Sources/BBUpdates/AppcastRelease.swift", r'minimumSystemVersion: String = "(\d+)\.(\d+)"',
     "a release entry's default minimumSystemVersion"),
    ("Sources/AppcastTool/BBAppcast.swift", r'minimumSystemVersion: String = "(\d+)\.(\d+)"',
     "`bb-appcast add`'s default --minimum-system-version"),
]

XCODE_ACTION = ".github/actions/select-xcode/action.yml"
XCODE_PATH = re.compile(r"\bXcode[_-]\d+(?:\.\d+)*(?:\.app)?")
# Where an Xcode path may not be written: the documents and the scripts. `.github/` is the
# workflow policy's.
XCODE_ROOTS = ["docs", ".claude", "Tools", "Packaging"]
XCODE_TOP_LEVEL = (".md",)
XCODE_EXTENSIONS = (".md", ".sh", ".py", ".txt", ".yml", ".yaml", ".json")
XCODE_SKIPPED_DIRS = {".build", "node_modules", "headers", "worktrees"}
# The two checks that hold the rule spell the pattern, and their self-tests the path.
XCODE_EXEMPT = {"Tools/ci/workflow-policy.py", "Tools/ci/version-agreement.py"}


def read(root, path):
    with open(os.path.join(root, path), encoding="utf-8") as handle:
        return handle.read()


def version(major, minor):
    return f"{int(major)}.{int(minor or 0)}"


def line_of(text, offset):
    return text.count("\n", 0, offset) + 1


def manifest_floor(text):
    """The `.macOS(.vNN)` match in `platforms:`, read with `//` comments removed: the
    manifest's comments name other packages' platforms."""
    code = "\n".join(line.split("//", 1)[0] for line in text.split("\n"))
    return MANIFEST_FLOOR.search(code)


def check_floor(root):
    problems = []
    found = manifest_floor(read(root, MANIFEST))
    if not found:
        return [f"{MANIFEST}:1: no `.macOS(.vNN)` in `platforms:`. Fix: declare the floor "
                f"there; it is the source every other spelling is checked against."]
    floor = version(found.group(1), found.group(2))
    for path, pattern, purpose in SPELLINGS:
        try:
            text = read(root, path)
        except FileNotFoundError:
            problems.append(f"{path}:1: missing, and it carries {purpose}. Fix: restore it, or "
                            f"remove its row from SPELLINGS in Tools/ci/version-agreement.py.")
            continue
        matches = list(re.finditer(pattern, text, re.M))
        if len(matches) != 1:
            problems.append(f"{path}:1: {purpose} found {len(matches)} times, not once. Fix: "
                            f"update its pattern in SPELLINGS in Tools/ci/version-agreement.py.")
            continue
        have = version(matches[0].group(1), matches[0].group(2))
        if have != floor:
            problems.append(f"{path}:{line_of(text, matches[0].start())}: {purpose} says "
                            f"{have}; Package.swift declares {floor}. Fix: change it to "
                            f"{floor}.")
    return problems


def xcode_candidates(root):
    for name in sorted(os.listdir(root)):
        if name.endswith(XCODE_TOP_LEVEL) and os.path.isfile(os.path.join(root, name)):
            yield name
    for top in XCODE_ROOTS:
        base = os.path.join(root, top)
        for directory, subdirectories, names in os.walk(base):
            subdirectories[:] = sorted(d for d in subdirectories
                                       if d not in XCODE_SKIPPED_DIRS and not d.startswith("."))
            for name in sorted(names):
                if name.endswith(XCODE_EXTENSIONS):
                    yield os.path.relpath(os.path.join(directory, name), root)


def check_xcode(root):
    problems = []
    for path in xcode_candidates(root):
        if path in XCODE_EXEMPT:
            continue
        try:
            text = read(root, path)
        except (UnicodeDecodeError, OSError):
            continue
        for match in XCODE_PATH.finditer(text):
            problems.append(f"{path}:{line_of(text, match.start())}: an Xcode path, "
                            f"`{match.group(0)}`, outside {XCODE_ACTION}. Fix: name the action "
                            f"instead of the version, so the version is written once.")
    return problems


def check(root):
    return check_floor(root) + check_xcode(root)


def self_test():
    failures = []
    if check(ROOT):
        failures.append("the committed tree disagrees; run the check without --self-test")

    def broken(edit_path, old, new, expect):
        with tempfile.TemporaryDirectory() as scratch:
            for path in [MANIFEST] + [row[0] for row in SPELLINGS]:
                os.makedirs(os.path.dirname(os.path.join(scratch, path)) or scratch,
                            exist_ok=True)
                shutil.copy(os.path.join(ROOT, path), os.path.join(scratch, path))
            target = os.path.join(scratch, edit_path)
            text = read(scratch, edit_path) if os.path.exists(target) else ""
            if old not in text:
                failures.append(f"the anchor {old!r} is not in {edit_path}; update the self-test")
                return
            os.makedirs(os.path.dirname(target), exist_ok=True)
            with open(target, "w", encoding="utf-8") as handle:
                handle.write(text.replace(old, new, 1))
            found = check(scratch)
            if not any(expect in line for line in found):
                failures.append(f"{edit_path}: {old!r} -> {new!r} did not report {expect!r} "
                                f"(reported: {found or 'nothing'})")
            else:
                print("ok   " + next(line for line in found if expect in line))

    floor_rows = {
        ".swiftlint.yml": ('macOS_deployment_target: "14.0"', 'macOS_deployment_target: "15.0"'),
        "Packaging/Info.plist": ("<string>14.0</string>", "<string>15.0</string>"),
        "Tools/compat/check.py": ("FLOOR = (14, 0)", "FLOOR = (15, 0)"),
        "Tools/observation-probe/Package.swift": (".macOS(.v14)", ".macOS(.v15)"),
        "Tools/send-probe/Package.swift": (".macOS(.v14)", ".macOS(.v15)"),
        "Sources/BBUpdates/Appcast.swift": ('String = "14.0"', 'String = "15.0"'),
        "Sources/BBUpdates/AppcastRelease.swift": ('String = "14.0"', 'String = "15.0"'),
        "Sources/AppcastTool/BBAppcast.swift": ('String = "14.0"', 'String = "15.0"'),
    }
    if set(floor_rows) != {row[0] for row in SPELLINGS}:
        failures.append("the self-test does not break every row of SPELLINGS")
    for path, (old, new) in floor_rows.items():
        broken(path, old, new, f"{path}:")
    # The source moves and every copy is now behind it.
    broken(MANIFEST, ".macOS(.v14)", ".macOS(.v15)", "Package.swift declares 15.0")
    # A spelling the pattern stops finding is a failure, not a pass.
    broken(".swiftlint.yml", "macOS_deployment_target:", "macos_target:", "found 0 times")
    # An Xcode path in a document.
    with tempfile.TemporaryDirectory() as scratch:
        os.makedirs(os.path.join(scratch, "docs"))
        with open(os.path.join(scratch, "docs", "NOTE.md"), "w", encoding="utf-8") as handle:
            handle.write("CI selects /Applications/Xcode_26.6.app.\n")
        found = check_xcode(scratch)
        if not any("docs/NOTE.md:1" in line for line in found):
            failures.append(f"an Xcode path in a document was not reported ({found})")
        else:
            print("ok   " + found[0])

    for failure in failures:
        print("FAIL: " + failure)
    print(f"version-agreement self-test: {'failed' if failures else 'passed'}")
    return 1 if failures else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--self-test", action="store_true",
                        help="break a copy of each spelling and check it is reported")
    args = parser.parse_args()
    if args.self_test:
        return self_test()
    problems = check(ROOT)
    for problem in problems:
        print(problem)
    floor = manifest_floor(read(ROOT, MANIFEST))
    print(f"version-agreement: {len(problems)} problem(s); floor "
          f"{version(floor.group(1), floor.group(2)) if floor else 'undeclared'}, "
          f"{len(SPELLINGS)} spelling(s) checked")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
