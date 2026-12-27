#!/bin/bash
#
# Builds BlueBubbles.app as a universal binary.
#
# The app bundle exists even though the server is usable headless, and that is not
# ceremony: several macOS APIs the server depends on refuse to work outside a bundle.
# UNUserNotificationCenter.current() TERMINATES the process when Bundle.main has no
# identifier (not an exception, an abort) which is how the first real boot of this server
# died. TCC also keys permission grants on the bundle identifier, so Full Disk Access,
# Automation and Contacts are grantable only to a bundle.
#
# Phase 10's SwiftUI app becomes the CFBundleExecutable and this script stops changing.
#
# Usage:
#   Packaging/build-app.sh [--output DIR] [--configuration release]

set -euo pipefail

# `.env` from the CURRENT DIRECTORY, before the `cd` below: the file is chosen by
# where you stand, not by where this script lives or where it is about to go. A
# name already in the environment wins, so a `VAR=… ` prefix still overrides the
# file. See Tools/dotenv.sh.
# shellcheck source=../Tools/dotenv.sh
source "$(cd "$(dirname "$0")/../Tools" && pwd)/dotenv.sh"
bb_load_dotenv
# The SDK stamp `swift build` writes is wrong on Xcode 27; see Tools/sdk-stamp.sh.
# shellcheck source=../Tools/sdk-stamp.sh
source "$(cd "$(dirname "$0")/../Tools" && pwd)/sdk-stamp.sh"
# The second build for the injected helpers, and its slice check; see Tools/helper-build.sh.
# shellcheck source=../Tools/helper-build.sh
source "$(cd "$(dirname "$0")/../Tools" && pwd)/helper-build.sh"
# The Swift libraries macOS 14 and 15 lack, and the check that nothing loads from the build
# machine; see Tools/swift-runtime.sh.
# shellcheck source=../Tools/swift-runtime.sh
source "$(cd "$(dirname "$0")/../Tools" && pwd)/swift-runtime.sh"
# The bundle layout, shared with the dev bundle; see Tools/app-bundle.sh.
# shellcheck source=../Tools/app-bundle.sh
source "$(cd "$(dirname "$0")/../Tools" && pwd)/app-bundle.sh"

cd "$(dirname "$0")/.."
ROOT="$PWD"

OUTPUT="$ROOT/.build/package"
CONFIGURATION="release"
SPARKLE_PUBLIC_KEY="${SPARKLE_PUBLIC_KEY:-}"
# Whether a missing Sparkle key is fatal. Off for a local build, which legitimately has no
# signing key and produces an app that simply cannot verify an update. ON for a release, where
# the same silence ships installs that can never auto-update again; see below.
REQUIRE_SPARKLE_KEY=0
# A test build meant to update from a local feed (CONTRIBUTING.md, "Exercising an update end to
# end"). Stamped into the bundle, because a release build reads its feed from nowhere else.
UPDATE_FEED_URL="${BB_UPDATE_FEED_URL:-}"

while [ $# -gt 0 ]; do
    case "$1" in
        --output) OUTPUT="$2"; shift 2 ;;
        --configuration) CONFIGURATION="$2"; shift 2 ;;
        --require-sparkle-key) REQUIRE_SPARKLE_KEY=1; shift ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

# A release ships the published feed and no other: the feed is where every install learns what
# to download, and the stamp is the only way to change it.
if [ -n "$UPDATE_FEED_URL" ] && [ "$REQUIRE_SPARKLE_KEY" -eq 1 ]; then
    echo "error: BB_UPDATE_FEED_URL is set for a release build (--require-sparkle-key)." >&2
    echo "error: A release must ship the published feed; unset it." >&2
    exit 1
fi

VERSION="$(tr -d '[:space:]' < Packaging/VERSION)"
# A monotonic build number from the commit count. Sparkle compares CFBundleVersion, and it
# must never go backwards: a date would, across a rebuild of an older tag.
BUILD="$(git rev-list --count HEAD 2>/dev/null || echo 1)"

APP="$OUTPUT/BlueBubbles.app"
echo "==> BlueBubbles $VERSION (build $BUILD), $CONFIGURATION"

# --- Universal binary ---------------------------------------------------------------------
#
# Both slices in one invocation. SwiftPM produces the lipo'd binary itself, which is more
# reliable than building twice and merging by hand: the two builds can otherwise disagree
# about a conditionally-compiled symbol and fail at link time rather than here.
echo "==> Building arm64 + x86_64"
# The SwiftUI app is what the bundle runs. The `bluebubbles-server` CLI is built too and
# placed alongside it, because a genuinely headless install should not need a WindowServer
# connection at all; see BlueBubblesApp.swift on why both exist.
# Both products in one invocation, and note that `swift build` accepts only ONE `--product`:
# passing two silently builds just one of them, which showed up here as lipo failing on a
# binary that was never produced. Building everything is also what the release needs anyway,
# since the helper dylib goes into the bundle too.
bb_sdk_stamp_flags
RESOLVE_FLAGS=()
if [ "${CI:-}" = "true" ] || [ "${GITHUB_ACTIONS:-}" = "true" ]; then
    RESOLVE_FLAGS=(--only-use-versions-from-resolved-file)
fi
swift build \
    --configuration "$CONFIGURATION" \
    --arch arm64 --arch x86_64 \
    ${RESOLVE_FLAGS[@]+"${RESOLVE_FLAGS[@]}"} \
    "${BB_SDK_STAMP_FLAGS[@]}"

BIN_PATH="$(swift build --configuration "$CONFIGURATION" --arch arm64 --arch x86_64 --show-bin-path)"
BINARY="$BIN_PATH/BlueBubblesApp"

# Asserted rather than assumed. A single-architecture build looks completely normal until an
# Intel user downloads it and it will not launch at all. The shared check, not a copy of it;
# see `bb_assert_slices` in Tools/helper-build.sh.
bb_assert_slices "$BINARY" arm64 x86_64
echo "==> Architectures: $BB_SLICES"

# --- The injected helpers -------------------------------------------------------------------
#
# A SECOND build, with DIFFERENT architectures from everything above, and that is the point
# rather than an oversight to tidy away: a helper must carry the slices of the app it is
# injected INTO, which is `arm64e + x86_64`, while the app and the CLI stay `arm64 + x86_64`.
# `bb_build_injected` builds both helpers and asserts their slices with `lipo`, failing the
# build on a mismatch, because dyld declines a wrong-slice insert without saying so. Why, and
# the measurement behind it: Tools/helper-build.sh.
bb_build_injected --slices release --configuration "$CONFIGURATION" -- \
    ${RESOLVE_FLAGS[@]+"${RESOLVE_FLAGS[@]}"} "${BB_SDK_STAMP_FLAGS[@]}"

# --- Bundle -------------------------------------------------------------------------------
#
# The one assembler, shared with `Tools/dev-bundle.sh` so the bundle a contributor tests in has
# this one's layout; see Tools/app-bundle.sh. `--slices` holds the CLI and Sparkle to both
# slices as well as the app binary.
bb_assemble_bundle --app "$APP" --bin-path "$BIN_PATH" --root "$ROOT" \
    --version "$VERSION" --build "$BUILD" --sparkle-public-key "$SPARKLE_PUBLIC_KEY" \
    --slices "arm64 x86_64" ${UPDATE_FEED_URL:+--update-feed-url "$UPDATE_FEED_URL"}

# An absent key is a NOTE locally and an ERROR for a release, and the difference is the whole
# point of the flag. `SUPublicEDKey` is what every installed copy uses to verify the signature
# on the next update: an empty one ships an install that rejects every future update forever,
# and there is no way to repair it remotely because the repair would itself be an update.
#
# The release workflow reads the key from `Packaging/SPARKLE_PUBLIC_KEY`, the committed public
# half, so the build needs no secret; a later step there proves the private key matches it.
if [ -z "$SPARKLE_PUBLIC_KEY" ]; then
    if [ "$REQUIRE_SPARKLE_KEY" -eq 1 ]; then
        echo "error: SPARKLE_PUBLIC_KEY is empty and --require-sparkle-key was given." >&2
        echo "error: This build would ship installs that can never auto-update." >&2
        echo "error: Export SPARKLE_PUBLIC_KEY from Packaging/SPARKLE_PUBLIC_KEY, which must" >&2
        echo "error: hold the public half of the release signing key." >&2
        exit 1
    fi
    echo "==> note: SPARKLE_PUBLIC_KEY is unset; this build cannot verify auto-updates"
fi

echo "==> Built $APP"
