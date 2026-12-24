#!/bin/bash
#  scan.sh
#  Unused-code detection with Periphery, held exactly to the committed baseline. One of the
#  six checks a change must pass (AGENTS.md); local only, never in CI.
#
#     Tools/periphery/scan.sh            # build an index, scan, compare with the baseline
#     Tools/periphery/scan.sh --record   # make the baseline match; new entries get no reason
#
#  THE BINARY IS PINNED BY HASH. Periphery is a third-party program, so it is fetched from
#  its own GitHub release into `.build/periphery/<version>/` (git-ignored, never system-wide),
#  and its archive's SHA-256 is compared with the one below before anything is unpacked or
#  run. The hash is the digest GitHub records for the release asset. To move the version,
#  change both lines and run `--record`, because a new Periphery finds new things.
#
#  ITS OWN BUILD. Periphery reads the compiler's index store. SwiftPM's default build system
#  writes none (measured with Xcode 27, Swift 6.4.2, with and without `-index-store-path`), so
#  this builds with `--build-system native`, which writes one, into `.build/periphery/build`:
#  a scratch path of its own, so the checkout's `.build` and its flags are never disturbed and
#  the other checks do not rebuild afterwards. SwiftPM marks `--build-system native` deprecated;
#  the day it is removed, this script stops working until Periphery reads the default build
#  system's output.
#
#  EXACT BOTH WAYS. `Tools/periphery/baseline.json` lists every unused declaration that stays,
#  by file, with one sentence each on why. The scan fails on a finding it does not list, on an
#  entry no finding matches, and on an entry with no reason; `baseline.py` decides, and its
#  header says why Periphery's own `--baseline` was not enough. `--record` drops what is no
#  longer found and adds what is new with an empty reason, which fails until someone writes
#  one, so nothing is accepted without a person saying why. Review its diff like code.
#
#  WHAT IT CANNOT SEE, and how each is handled. Retained wholesale by the options below,
#  because each would otherwise make every new type a finding: a method the Objective-C
#  runtime calls by selector (the helpers' swizzles and observers), an `@_cdecl` entry point
#  found with `dlsym`, and a property read only by synthesized Codable, Equatable or Hashable
#  code. Left to the baseline, each with its reason, because no option separates them from
#  dead code: an `isolation` parameter, a parameter a protocol or closure shape requires, a
#  SwiftUI `@State` read only through its `$` binding, a name a client knows by its spelling,
#  and a test fake's witness for a requirement that stays. Unused imports are not analyzed at
#  all: Periphery keys them by file and line, so any edit above an import would report it as
#  new.
#
#  It does not load `.env`: it runs a downloaded binary, and the signing key that file holds
#  stays out of that binary's environment.

set -euo pipefail

PERIPHERY_VERSION="3.8.0"
PERIPHERY_SHA256="07d4e286e31dd79164df39097e0b59f533c94badbe18158464a455ea88a166d7"

root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"

record=0
case "${1:-}" in
    "") ;;
    --record) record=1 ;;
    -h | --help) sed -n "2,42p" "$0"; exit 0 ;;
    *) echo "error: unknown option $1 (try --help)" >&2; exit 2 ;;
esac

home=".build/periphery/$PERIPHERY_VERSION"
binary="$home/periphery"
baseline="Tools/periphery/baseline.json"

if [ ! -x "$binary" ]; then
    archive=".build/periphery/periphery-$PERIPHERY_VERSION.zip"
    mkdir -p "$home"
    echo "==> Downloading Periphery $PERIPHERY_VERSION from its GitHub release"
    curl -fsSL -o "$archive" \
        "https://github.com/peripheryapp/periphery/releases/download/$PERIPHERY_VERSION/periphery-$PERIPHERY_VERSION.zip"
    actual="$(shasum -a 256 "$archive" | awk '{print $1}')"
    if [ "$actual" != "$PERIPHERY_SHA256" ]; then
        rm -f "$archive"
        echo "error: periphery-$PERIPHERY_VERSION.zip has SHA-256 $actual, not the pinned" >&2
        echo "error: $PERIPHERY_SHA256. Nothing was unpacked or run." >&2
        exit 1
    fi
    unzip -q -o "$archive" -d "$home"
    rm -f "$archive"
fi

scratch=".build/periphery/build"
echo "==> Building with an index store into $scratch"
swift build --build-system native --scratch-path "$scratch" --build-tests 2>&1 \
    | grep -v -e "'--build-system native' has been deprecated" | tail -1

options=(
    scan
    --skip-build
    --index-store-path "$scratch/debug/index/store"
    --relative-results
    --disable-update-check
    --quiet
    # The false positives a static scan cannot see past here, retained wholesale so a new
    # finding is a finding: a declaration the Objective-C runtime calls by selector (the
    # helpers' swizzles and observers), and a property read only by synthesized Codable,
    # Equatable or Hashable code.
    --retain-objc-accessible
    --retain-codable-properties
    --retain-encodable-properties
    --retain-equatable-properties
    --retain-hashable-properties
    --retain-swift-ui-previews
    --disable-unused-import-analysis
)
findings="$(mktemp -t periphery-findings)"
trap 'rm -f "$findings"' EXIT
"$binary" "${options[@]}" --format json > "$findings"
if [ "$record" = 1 ]; then
    python3 Tools/periphery/baseline.py "$findings" --record
else
    python3 Tools/periphery/baseline.py "$findings"
    echo "==> Periphery's findings match $baseline."
fi
