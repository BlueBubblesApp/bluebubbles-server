#!/usr/bin/env python3
"""Move every dependency to the newest version `Package.swift` allows, and say what moved.

    python3 Tools/deps/update.py               # swift package update, then the report
    python3 Tools/deps/update.py --self-test   # the report's logic, on hand-written pins

Updates are reviewed on a person's Mac, never opened as a pull request by a bot. A bot that
opens one needs a token that can write the repository, runs third-party code to do it, and
asks for a review of a `Package.resolved` diff that names revisions and nothing else. This
runs `swift package update` in the checkout, then prints what a reviewer needs: each pin that
moved, from which version and revision to which, with the repository it comes from; each
package that entered or left the graph; and each prebuilt binary whose checksum changed,
because a binary target is code nobody can read in the diff. It commits nothing.

Binary checksums are read from the manifests SwiftPM checked out under `.build/checkouts`, at
the pinned revisions before the update and after it. A manifest names its artifact's
checksum as a 64-character hex literal, and that literal is what is compared.

It refuses to start when `Package.resolved` already differs from `HEAD`, because the report
would then mix someone's edit with the update. It does not load `.env`: it resolves manifests
at revisions nobody has reviewed yet, and the signing key that file holds stays out of their
environment. See DEPENDENCIES.md, "Policy".
"""

import argparse
import json
import os
import re
import subprocess
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
RESOLVED = "Package.resolved"
CHECKSUM = re.compile(r'"([0-9a-f]{64})"')


def pins(text):
    """identity -> (location, version, revision) for a `Package.resolved` document."""
    document = json.loads(text)
    found = {}
    for pin in document.get("pins", []):
        state = pin.get("state", {})
        found[pin["identity"]] = (
            pin.get("location", ""),
            state.get("version") or state.get("branch") or "",
            state.get("revision", ""),
        )
    return found


def checksums(checkouts):
    """identity -> sorted 64-hex literals in each checkout's manifests."""
    found = {}
    if not os.path.isdir(checkouts):
        return found
    for name in sorted(os.listdir(checkouts)):
        directory = os.path.join(checkouts, name)
        if not os.path.isdir(directory):
            continue
        literals = set()
        for manifest in sorted(os.listdir(directory)):
            if manifest.startswith("Package") and manifest.endswith(".swift"):
                with open(os.path.join(directory, manifest), encoding="utf-8",
                          errors="replace") as handle:
                    literals |= set(CHECKSUM.findall(handle.read()))
        if literals:
            found[name.lower()] = sorted(literals)
    return found


def same_repository(old, new):
    """Whether two pin locations name one repository: a trailing `.git` or `/` and the case
    of a GitHub URL are spelling, and SwiftPM rewrites them between resolves."""
    def canonical(location):
        location = location.rstrip("/").lower()
        return location[:-4] if location.endswith(".git") else location
    return canonical(old) == canonical(new)


def report(before, after, sums_before, sums_after):
    """The lines to print, and whether anything moved."""
    lines = []
    moved = False
    for identity in sorted(set(before) | set(after)):
        old, new = before.get(identity), after.get(identity)
        if old is None:
            moved = True
            lines.append(f"NEW      {identity} {new[1]} ({new[2][:12]})  {new[0]}")
            lines.append("         A package entered the graph: read why before committing.")
        elif new is None:
            moved = True
            lines.append(f"REMOVED  {identity} {old[1]} ({old[2][:12]})  {old[0]}")
        elif old != new:
            moved = True
            lines.append(f"MOVED    {identity} {old[1]} ({old[2][:12]}) -> "
                         f"{new[1]} ({new[2][:12]})  {new[0]}")
            if same_repository(old[0], new[0]) is False:
                lines.append(f"         The repository changed: {old[0]} -> {new[0]}")
    for identity in sorted(set(sums_before) | set(sums_after)):
        old, new = sums_before.get(identity, []), sums_after.get(identity, [])
        if old != new:
            moved = True
            lines.append(f"BINARY   {identity}: checksum {', '.join(old) or 'none'} -> "
                         f"{', '.join(new) or 'none'}")
            lines.append("         A prebuilt artifact changed. Read the release it comes from.")
    return lines, moved


def run(command):
    print("==> " + " ".join(command), flush=True)
    subprocess.run(command, cwd=ROOT, check=True)


def update():
    dirty = subprocess.run(["git", "diff", "--quiet", "HEAD", "--", RESOLVED], cwd=ROOT)
    if dirty.returncode != 0:
        sys.exit(f"error: {RESOLVED} already differs from HEAD. Commit or restore it first: "
                 f"git restore {RESOLVED}")
    with open(os.path.join(ROOT, RESOLVED), encoding="utf-8") as handle:
        before = pins(handle.read())
    checkouts = os.path.join(ROOT, ".build", "checkouts")
    # The checkouts have to be at the committed pins for the "before" checksums to mean
    # anything, and a tree that has not resolved yet has none at all.
    run(["swift", "package", "resolve"])
    sums_before = checksums(checkouts)
    run(["swift", "package", "update"])
    with open(os.path.join(ROOT, RESOLVED), encoding="utf-8") as handle:
        after = pins(handle.read())
    sums_after = checksums(checkouts)

    lines, moved = report(before, after, sums_before, sums_after)
    print()
    if not moved:
        print("Nothing moved. Package.resolved is unchanged.")
        return 0
    print("\n".join(lines))
    print()
    print("Package.resolved is updated in the working tree and nothing is committed. Next:")
    print("  1. Read each moved package's release notes, and each NEW or BINARY line's source.")
    print("  2. Run the five checks (CLAUDE.md, \"Fast commands\").")
    print("  3. Update the version column in DEPENDENCIES.md for any major or minor move.")
    print("  4. Commit Package.resolved, or discard it with: git restore Package.resolved, then")
    print("     swift package resolve (twice if the first refuses a trait the newer manifest had).")
    return 0


def self_test():
    failures = []

    def expect(condition, message):
        if not condition:
            failures.append(message)

    def resolved(*entries):
        return json.dumps({"pins": [
            {"identity": i, "location": loc, "state": {"version": v, "revision": r}}
            for i, loc, v, r in entries]})

    old = pins(resolved(("a", "https://example.com/a.git", "1.0.0", "1" * 40),
                        ("b", "https://example.com/b.git", "2.0.0", "2" * 40),
                        ("gone", "https://example.com/g.git", "1.0.0", "3" * 40)))
    new = pins(resolved(("a", "https://example.com/a.git", "1.1.0", "4" * 40),
                        ("b", "https://example.com/b.git", "2.0.0", "2" * 40),
                        ("fresh", "https://example.com/f.git", "0.1.0", "5" * 40)))
    lines, moved = report(old, new, {"b": ["a" * 64]}, {"b": ["b" * 64]})
    text = "\n".join(lines)
    expect(moved, "a moved pin is not reported as a move")
    expect("MOVED    a 1.0.0 (111111111111) -> 1.1.0 (444444444444)  https://example.com/a.git"
           in text, "a moved pin does not name both versions, revisions and the URL:\n" + text)
    expect("NEW      fresh 0.1.0" in text, "a new package is not flagged")
    expect("REMOVED  gone 1.0.0" in text, "a removed package is not flagged")
    expect("BINARY   b: checksum " + "a" * 64 + " -> " + "b" * 64 in text,
           "a changed binary checksum is not flagged")
    expect(not any(line.startswith("MOVED    b") for line in lines), "an unmoved pin is reported")
    expect(same_repository("https://github.com/x/Y.git", "https://github.com/x/y"),
           "a `.git` suffix or a case difference is reported as a new repository")
    expect(not same_repository("https://github.com/x/y.git", "https://github.com/z/y.git"),
           "a different owner is not reported as a new repository")
    _, still = report(old, old, {"b": ["a" * 64]}, {"b": ["a" * 64]})
    expect(not still, "an unchanged graph is reported as moved")
    expect(CHECKSUM.findall('checksum: "' + "c" * 64 + '"') == ["c" * 64],
           "the checksum literal is not recognized")

    for failure in failures:
        print("FAIL: " + failure)
    print(f"update.py self-test: {'failed' if failures else 'passed'}")
    return 1 if failures else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--self-test", action="store_true",
                        help="check the report's logic and change nothing")
    args = parser.parse_args()
    return self_test() if args.self_test else update()


if __name__ == "__main__":
    sys.exit(main())
