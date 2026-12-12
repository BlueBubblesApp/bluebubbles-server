#!/bin/bash
#  scan.sh
#  Unused-code detection with Periphery, reporting only what the committed baseline does not
#  already list. Local only: never in CI, never in the normal build.
#
#     Tools/periphery/scan.sh                    # build an index, scan, print NEW findings
#     Tools/periphery/scan.sh --write-baseline   # accept every current finding as known
#
#  THE BINARY IS PINNED BY HASH. Periphery is a third-party program, so it is fetched from
#  its own GitHub release into `.build/periphery/<version>/` (git-ignored, never system-wide),
#  and its archive's SHA-256 is compared with the one below before anything is unpacked or
#  run. The hash is the digest GitHub records for the release asset. To move the version,
#  change both lines and run `--write-baseline`, because a new Periphery finds new things.
#
#  ITS OWN BUILD. Periphery reads the compiler's index store. SwiftPM's default build system
#  writes none (measured with Xcode 27, Swift 6.4.2, with and without `-index-store-path`), so
#  this builds with `--build-system native`, which writes one, into `.build/periphery/build`:
#  a scratch path of its own, so the checkout's `.build` and its flags are never disturbed and
#  the five checks do not rebuild afterwards. SwiftPM marks `--build-system native` deprecated;
#  the day it is removed, this script stops working until Periphery reads the default build
#  system's output.
#
#  NEW FINDINGS ONLY. `Tools/periphery/baseline.json` lists every finding accepted as known,
#  by Periphery's USR for each declaration, one per line so its diff can be read. The scan
#  exits non-zero only on a finding that is not in it. Remove the code, or run
#  `--write-baseline` to accept the new set, and review that diff like code.
#
#  WHAT IT CANNOT SEE, and how each is handled. Retained wholesale by the options below,
#  because each would otherwise make every new type a finding: a method the Objective-C
#  runtime calls by selector (the helpers' swizzles and observers), an `@_cdecl` entry point
#  found with `dlsym`, and a property read only by synthesized Codable, Equatable or Hashable
#  code. Left in the baseline, because no option separates them from real dead code: a name
#  looked up by string (event names, helper actions), a protocol requirement no caller uses
#  through the protocol, a test fake's unused member, and a parameter a protocol or closure
#  shape requires. Unused imports are not analyzed at all: Periphery keys them by file and
#  line, so any edit above an import would report it as new.
#
#  It does not load `.env`: it runs a downloaded binary, and the signing key that file holds
#  stays out of that binary's environment.

set -euo pipefail

PERIPHERY_VERSION="3.8.0"
PERIPHERY_SHA256="07d4e286e31dd79164df39097e0b59f533c94badbe18158464a455ea88a166d7"

root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"

write_baseline=0
case "${1:-}" in
    "") ;;
    --write-baseline) write_baseline=1 ;;
    -h | --help) sed -n "2,30p" "$0"; exit 0 ;;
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
if [ "$write_baseline" = 1 ]; then
    "$binary" "${options[@]}" --write-baseline "$baseline" > /dev/null || true
    # One USR per line, sorted, so accepting a finding is a one-line diff.
    python3 -c 'import json, sys
path = sys.argv[1]
with open(path, encoding="utf-8") as handle:
    document = json.load(handle)
document["v1"]["usrs"] = sorted(set(document["v1"]["usrs"]))
with open(path, "w", encoding="utf-8") as handle:
    handle.write(json.dumps(document, indent=1) + "\n")' "$baseline"
    echo "==> Wrote $baseline. Review its diff before committing it."
    exit 0
fi
if "$binary" "${options[@]}" --baseline "$baseline" --strict; then
    echo "==> No findings beyond $baseline."
else
    echo "==> The findings above are not in $baseline. Remove the unused code, or accept"
    echo "    them with: Tools/periphery/scan.sh --write-baseline"
    exit 1
fi
