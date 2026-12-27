#!/usr/bin/env python3
"""Decide which optional build/test steps a pull request or local branch needs from its changed files.

    python3 Tools/ci/pr-scope.py                 # print `run_swift=...` and `run_send_probe=...`
    python3 Tools/ci/pr-scope.py --base master   # classify local branch + working tree vs a ref
    python3 Tools/ci/pr-scope.py --self-test     # verify path classification rules

Fails safe: outside a `pull_request` event (unless `--base` is given), when `--force-all` is
passed, or whenever the base commit is unavailable, every flag answers `true`.
"""

import argparse
import os
import subprocess
import sys

# Files that cannot affect compiled binaries, OpenAPI schemas, or agent/header contracts.
DOCS_ONLY_EXACT = frozenset({
    "README.md",
    "CONTRIBUTING.md",
    "CLA.md",
    "CLA-ENTITY.md",
    "COMMERCIAL.md",
    "LICENSE.md",
    "THIRD_PARTY_LICENSES.txt",
})
DOCS_ONLY_PREFIXES = (
    "docs/images/",
    "Artwork/",
)
DOCS_ONLY_EXTENSIONS = (
    ".png",
    ".jpg",
    ".jpeg",
    ".gif",
    ".webp",
    ".svg",
    ".psd",
    ".ico",
    ".icns",
)

# Paths that can affect `Tools/send-probe` (which links `BBCore` and `BBAppleScript`).
SEND_PROBE_EXACT = frozenset({
    "Package.swift",
    "Package.resolved",
    ".swift-version",
    ".swiftlint.yml",
})
SEND_PROBE_PREFIXES = (
    "Tools/send-probe/",
    "Sources/BBCore/",
    "Sources/BBDiagnostics/",
    "Sources/BBAppleScript/",
    "Plugins/BannedPatterns/",
)


def is_docs_or_media_only(path):
    """True when `path` is prose documentation or image artwork outside code/API/headers."""
    if path in DOCS_ONLY_EXACT:
        return True
    if path.startswith(DOCS_ONLY_PREFIXES):
        return True
    if path.lower().endswith(DOCS_ONLY_EXTENSIONS):
        return True
    if path.startswith("docs/") and path.endswith(".md"):
        if path.startswith(("docs/api/", "docs/headers/")):
            return False
        return True
    return False


def affects_send_probe(path):
    if path in SEND_PROBE_EXACT:
        return True
    return path.startswith(SEND_PROBE_PREFIXES)


def classify(paths):
    """Return (run_swift, run_send_probe) for a non-empty list of changed repository paths."""
    if not paths:
        return True, True
    run_swift = any(not is_docs_or_media_only(p) for p in paths)
    run_send_probe = any(affects_send_probe(p) for p in paths)
    return run_swift, run_send_probe


def pr_changed_files():
    """Return paths changed in a GitHub pull_request merge commit, or None if unavailable."""
    try:
        subprocess.check_call(
            ["git", "rev-parse", "--verify", "--quiet", "HEAD^1"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        output = subprocess.check_output(
            ["git", "diff", "--name-only", "--no-renames", "HEAD^1", "HEAD"],
            text=True,
        )
    except (subprocess.CalledProcessError, FileNotFoundError):
        return None
    return [line.strip() for line in output.splitlines() if line.strip()]


def local_changed_files(base_ref):
    """Return committed, staged, unstaged, and untracked paths relative to `base_ref`, or None."""
    try:
        merge_base = subprocess.check_output(
            ["git", "merge-base", base_ref, "HEAD"],
            text=True,
            stderr=subprocess.DEVNULL,
        ).strip()
        if not merge_base:
            return None
        diff_output = subprocess.check_output(
            ["git", "diff", "--name-only", "--no-renames", merge_base],
            text=True,
        )
        untracked_output = subprocess.check_output(
            ["git", "ls-files", "--others", "--exclude-standard"],
            text=True,
        )
    except (subprocess.CalledProcessError, FileNotFoundError):
        return None
    paths = {
        line.strip()
        for line in (diff_output.splitlines() + untracked_output.splitlines())
        if line.strip()
    }
    return sorted(paths)


def self_test():
    # Pure docs / images PR skips Swift build and send-probe
    assert classify(["README.md", "docs/images/readme/home.png"]) == (False, False)
    assert classify(["docs/AUTH.md", "COMMERCIAL.md", "Artwork/Icons/macos/dock-icon.png"]) == (
        False,
        False,
    )
    # Agent guides, OpenAPI docs, and header dumps still run Swift build
    assert classify(["AGENTS.md"]) == (True, False)
    assert classify(["docs/api/openapi.json"]) == (True, False)
    assert classify(["docs/headers/macos-26/IMCore.h"]) == (True, False)
    # Typical UI / handler PR runs Swift build, skips send-probe
    assert classify(["Sources/BlueBubblesApp/HomeView.swift", "Tests/BBHandlersTests/Foo.swift"]) == (
        True,
        False,
    )
    # Changes to send-probe inputs run both
    assert classify(["Sources/BBCore/Timeout.swift"]) == (True, True)
    assert classify(["Sources/BBAppleScript/Sender.swift"]) == (True, True)
    assert classify(["Tools/send-probe/Sources/SendProbe/main.swift"]) == (True, True)
    assert classify(["Package.resolved"]) == (True, True)
    # Empty list fails safe
    assert classify([]) == (True, True)
    # Missing ref fails safe
    assert local_changed_files("refs/heads/__nonexistent_ref_for_selftest__") is None
    print("pr-scope self-test: passed (12 cases)")
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--self-test", action="store_true", help="verify classification rules")
    parser.add_argument(
        "--base",
        help="classify local branch and working-tree changes against this git ref",
    )
    parser.add_argument(
        "--force-all",
        action="store_true",
        help="always output true for every flag (used for releases and non-PR runs)",
    )
    args = parser.parse_args()
    if args.self_test:
        return self_test()

    event_name = os.environ.get("GITHUB_EVENT_NAME", "")
    if args.force_all:
        run_swift, run_send_probe = True, True
    elif args.base:
        paths = local_changed_files(args.base)
        run_swift, run_send_probe = classify(paths) if paths is not None else (True, True)
    elif event_name != "pull_request":
        run_swift, run_send_probe = True, True
    else:
        paths = pr_changed_files()
        run_swift, run_send_probe = classify(paths) if paths is not None else (True, True)

    print(f"run_swift={'true' if run_swift else 'false'}")
    print(f"run_send_probe={'true' if run_send_probe else 'false'}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
