#  app-bundle.sh
#  Assembles BlueBubbles.app from a SwiftPM build directory. Sourced, never run.
#
#  Two scripts produce the bundle: `Packaging/build-app.sh` (the universal release) and
#  `Tools/dev-bundle.sh` (a single-architecture copy for this Mac, the one permission-shaped
#  work is tested in). They differ in what they BUILD and how they SIGN. They must not differ in
#  what the bundle CONTAINS, because the dev bundle is only worth testing in while it is the
#  release's layout: a path, a nested bundle, a resource or a plist key that one has and the
#  other lacks is a test that passes on a bundle no user runs.
#
#  So the layout is assembled here, once. Each script builds the products (and the injected
#  helpers, through `bb_build_injected`), calls `bb_assemble_bundle`, and then signs.
#  `ToolScriptTests` fails the build on a bundling script that assembles a part of the layout
#  itself.
#
#  Requires the caller to have sourced Tools/sdk-stamp.sh (`bb_assert_sdk_stamp`),
#  Tools/helper-build.sh (`bb_assert_slices`, and `BB_INJECTED_DYLIBS` from
#  `bb_build_injected`) and Tools/swift-runtime.sh (`bb_bundle_swift_runtime`).

# No shebang: this file is sourced, never executed.
# shellcheck shell=bash

# bb_assemble_bundle --app APP --bin-path DIR --root ROOT --version VERSION --build BUILD
#                    [--sparkle-public-key KEY] [--slices "SLICE..."] [--update-feed-url URL]
#
# Replaces APP with a bundle built from the products in DIR (`swift build --show-bin-path`):
# the app binary, the nested CLI bundle, the launch agent, the injected helpers (which
# `bb_build_injected` must already have produced), Sparkle, the Swift back-deployment
# libraries, the resource bundles, the icon and `Info.plist`. ROOT is the repository root.
# `--slices` asserts the app binary, the CLI and Sparkle carry every slice listed; a build
# that is only for this Mac passes none. `--update-feed-url` replaces the published feed in
# both bundles' `SUFeedURL`, for a test build meant to update from a local feed: a release
# build takes the feed from its own signed bundle and from nowhere else (`UpdateFeed`), so this
# is the one way to point one elsewhere, and `build-app.sh` refuses it for a release. Nothing is signed: that is the caller's next step,
# and it has to come after this one, because the Swift runtime step rewrites load commands.
bb_assemble_bundle() {
    local app="" bin_path="" root="" version="" build="" sparkle_key="" slices="" feed_url=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --app) app="$2"; shift 2 ;;
            --bin-path) bin_path="$2"; shift 2 ;;
            --root) root="$2"; shift 2 ;;
            --version) version="$2"; shift 2 ;;
            --build) build="$2"; shift 2 ;;
            --sparkle-public-key) sparkle_key="$2"; shift 2 ;;
            --slices) slices="$2"; shift 2 ;;
            --update-feed-url) feed_url="$2"; shift 2 ;;
            *) echo "error: bb_assemble_bundle: unknown argument $1" >&2; return 2 ;;
        esac
    done
    if [ -z "$app" ] || [ -z "$bin_path" ] || [ -z "$root" ] || [ -z "$version" ] || [ -z "$build" ]; then
        echo "error: bb_assemble_bundle needs --app, --bin-path, --root, --version and --build" >&2
        return 2
    fi
    local required
    for required in bb_assert_sdk_stamp bb_assert_slices bb_bundle_swift_runtime; do
        if ! declare -F "$required" >/dev/null; then
            echo "error: bb_assemble_bundle needs $required; source its library first" >&2
            return 2
        fi
    done
    # The `+x` guard first: the system /bin/bash is 3.2, where reading an unset array under
    # `set -u` is an unbound-variable error rather than an empty list.
    if [ -z "${BB_INJECTED_DYLIBS+x}" ] || [ "${#BB_INJECTED_DYLIBS[@]}" -eq 0 ]; then
        echo "error: bb_assemble_bundle needs the injected helpers; run bb_build_injected first" >&2
        return 2
    fi

    local binary="$bin_path/BlueBubblesApp"
    if [ ! -f "$binary" ]; then
        echo "error: $binary does not exist. Run 'swift build' first." >&2
        return 1
    fi

    echo "==> Assembling $app from $bin_path"
    rm -rf "$app"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"

    cp "$binary" "$app/Contents/MacOS/BlueBubbles"
    chmod +x "$app/Contents/MacOS/BlueBubbles"
    bb_assert_sdk_stamp "$app/Contents/MacOS/BlueBubbles" || return 1
    if [ -n "$slices" ]; then
        # shellcheck disable=SC2086 # $slices is a space-separated list by construction.
        bb_assert_slices "$app/Contents/MacOS/BlueBubbles" $slices || return 1
    fi

    # --- The headless CLI ---------------------------------------------------------------------
    #
    # Inside the bundle so it is covered by the same notarization ticket, and in its OWN nested
    # bundle rather than `Contents/MacOS`. `keychain-access-groups` is a restricted entitlement,
    # authorized only by an embedded provisioning profile, and a profile can only live inside a
    # bundle. A bare Mach-O in `Contents/MacOS` does NOT inherit the containing bundle's
    # profile: signed with the entitlement it is killed at launch (SIGKILL, nothing catchable),
    # and signed without it every keychain call returns `errSecMissingEntitlement`.
    #
    # Wrapping it in a bundle costs nothing it cares about. A `.app` is a directory layout, not
    # a GUI contract: this binary never creates an NSApplication, so it still runs over SSH and
    # with no WindowServer connection, which is why the CLI exists as its own product.
    #
    # Its bundle identifier differs from the app's: the profile grants the keychain group as a
    # TEAM wildcard, so both binaries reach the same items without a second profile.
    local cli_app=""
    if [ -f "$bin_path/bluebubbles-server" ]; then
        cli_app="$app/Contents/Helpers/bluebubbles-server.app"
        mkdir -p "$cli_app/Contents/MacOS"
        cp "$bin_path/bluebubbles-server" "$cli_app/Contents/MacOS/bluebubbles-server"
        chmod +x "$cli_app/Contents/MacOS/bluebubbles-server"
        bb_assert_sdk_stamp "$cli_app/Contents/MacOS/bluebubbles-server" || return 1
        if [ -n "$slices" ]; then
            # shellcheck disable=SC2086 # $slices is a space-separated list by construction.
            bb_assert_slices "$cli_app/Contents/MacOS/bluebubbles-server" $slices || return 1
        fi
        cat > "$cli_app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>com.BlueBubbles.BlueBubbles-Server.cli</string>
    <key>CFBundleExecutable</key>
    <string>bluebubbles-server</string>
    <key>CFBundleName</key>
    <string>BlueBubbles Server</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$version</string>
    <key>CFBundleVersion</key>
    <string>$build</string>
    <!--
        Never shown, and never launched by LaunchServices; this is invoked by path. The key
        is here because a bundle without it can be treated as a UI-capable application, and a
        headless tool should not be able to appear in the Dock even by accident.
    -->
    <key>LSBackgroundOnly</key>
    <true/>
</dict>
</plist>
PLIST
    fi

    # --- The launch agent ---------------------------------------------------------------------
    #
    # The plist that starts the app at login and restarts it when it stops without meaning to,
    # at `Contents/Library/LaunchAgents/`, the ONLY place `SMAppService.agent(plistName:)`
    # looks. One committed file, and LaunchAgentContractTests holds it to the constants the app
    # registers with.
    local agent_plist="$root/Packaging/com.BlueBubbles.BlueBubbles-Server.agent.plist"
    mkdir -p "$app/Contents/Library/LaunchAgents"
    cp "$agent_plist" "$app/Contents/Library/LaunchAgents/"
    plutil -lint -s "$app/Contents/Library/LaunchAgents/$(basename "$agent_plist")" || {
        echo "error: the launch agent plist does not parse; the app would register nothing." >&2
        return 1
    }
    echo "==> Bundled the launch agent"

    # --- The injected helpers -----------------------------------------------------------------
    #
    # Built by the caller through `bb_build_injected`, for the slices of the app each is
    # injected INTO, which is not the slice of this bundle's binaries (Tools/helper-build.sh).
    # They travel inside the bundle so their paths are stable and inside the signed container:
    # a helper sitting loose in a temporary directory is one a user can replace. Both of them;
    # see BB_HELPER_PRODUCTS.
    mkdir -p "$app/Contents/Frameworks"
    local built
    for built in "${BB_INJECTED_DYLIBS[@]}"; do
        cp "$built" "$app/Contents/Frameworks/"
        bb_assert_sdk_stamp "$app/Contents/Frameworks/$(basename "$built")" || return 1
        echo "==> Bundled $(basename "$built") (${BB_INJECTED_SLICES:-})"
    done

    # --- Sparkle ------------------------------------------------------------------------------
    #
    # SwiftPM places the framework beside the binary (which is how `swift run` finds it) and
    # does nothing further; the bundle finds it through the `@executable_path/../Frameworks`
    # rpath Package.swift adds to the app target. The app links it, so a bundle without it dies
    # at load with "Library not loaded", whether or not the updater ever starts. `cp -R` rather
    # than ditto: it keeps the `Versions/` symlinks, and a framework whose symlinks were
    # resolved into copies has a broken seal that notarization rejects.
    local sparkle="$bin_path/Sparkle.framework"
    if [ ! -d "$sparkle" ]; then
        echo "error: no Sparkle.framework at $sparkle. The app links it; without it the" >&2
        echo "error: bundle dies at load with 'Library not loaded'." >&2
        return 1
    fi
    rm -rf "$app/Contents/Frameworks/Sparkle.framework"
    cp -R "$sparkle" "$app/Contents/Frameworks/"
    if [ -n "$slices" ]; then
        # shellcheck disable=SC2086 # $slices is a space-separated list by construction.
        bb_assert_slices "$app/Contents/Frameworks/Sparkle.framework/Sparkle" $slices || return 1
        echo "==> Bundled Sparkle.framework ($BB_SLICES)"
    else
        echo "==> Bundled Sparkle.framework"
    fi

    # --- The Swift back-deployment libraries --------------------------------------------------
    #
    # After every binary and framework is in place, because it reads their load commands, and
    # before signing, because it edits them. Without it the app and the CLI abort in dyld on
    # Sonoma and Sequoia, a failure no build machine on macOS 26 or later can reproduce. Why,
    # and what it checks: Tools/swift-runtime.sh.
    bb_bundle_swift_runtime "$app" || return 1

    # --- SwiftPM resource bundles -------------------------------------------------------------
    #
    # Dependencies that ship resources build a `*.bundle` beside the binary and find it through
    # `Bundle.main.resourceURL` at RUNTIME. Copying the executable alone produces an app that
    # starts, serves requests, and then aborts the first time one is needed: PhoneNumberKit
    # calls `fatalError("unable to find bundle")`, which is not catchable.
    #
    # Test bundles are EXCLUDED. `swift build` produces one per test target that has resources,
    # in the same directory as the real ones, so a naive copy ships recorded fixtures inside the
    # app: test data in a user-facing artifact.
    local bundle_count=0 resource
    for resource in "$bin_path"/*.bundle; do
        [ -e "$resource" ] || continue
        case "$(basename "$resource")" in
            *Tests.bundle)
                echo "==> Skipping test bundle $(basename "$resource")"
                continue
                ;;
        esac
        cp -R "$resource" "$app/Contents/Resources/"
        # The nested CLI is a bundle of its own: `Bundle.main` there is
        # `Helpers/bluebubbles-server.app`, so it looks in ITS Resources and never in the
        # app's. Without its own copy, the headless binary CONTRIBUTING.md documents started,
        # served, and aborted on the first phone number it parsed. The app's UI bundle is not
        # its business.
        if [ -n "$cli_app" ] && [ "$(basename "$resource")" != "BlueBubbles_BlueBubblesApp.bundle" ]; then
            mkdir -p "$cli_app/Contents/Resources"
            cp -R "$resource" "$cli_app/Contents/Resources/"
        fi
        bundle_count=$((bundle_count + 1))
    done
    echo "==> Copied $bundle_count resource bundle(s)"
    # Asserted, not assumed: a dependency that gains resources later would otherwise bring the
    # same crash back silently, on one code path at runtime.
    if [ "$bundle_count" -eq 0 ]; then
        echo "error: no resource bundles were copied. PhoneNumberKit ships one and the app" >&2
        echo "error: aborts without it; check whether the build actually produced them." >&2
        return 1
    fi
    if [ -n "$cli_app" ] && [ ! -d "$cli_app/Contents/Resources/PhoneNumberKit_PhoneNumberKit.bundle" ]; then
        echo "error: the CLI bundle has no PhoneNumberKit resources; it would abort at runtime." >&2
        return 1
    fi

    # --- License and third-party notices ------------------------------------------------------
    #
    # Shipped inside both the GUI app and nested CLI bundles so every binary distribution
    # carries `LICENSE.md` (with its `Required Notice:` line) and `THIRD_PARTY_LICENSES.txt`
    # for the MIT and Apache-2.0 dependencies linked or vendored into the bundle.
    local notice_file
    for notice_file in LICENSE.md THIRD_PARTY_LICENSES.txt; do
        if [ ! -f "$root/$notice_file" ]; then
            echo "error: $root/$notice_file is missing; binary distributions must carry it." >&2
            return 1
        fi
        cp "$root/$notice_file" "$app/Contents/Resources/$notice_file"
        if [ -n "$cli_app" ]; then
            mkdir -p "$cli_app/Contents/Resources"
            cp "$root/$notice_file" "$cli_app/Contents/Resources/$notice_file"
        fi
    done
    echo "==> Bundled LICENSE.md and THIRD_PARTY_LICENSES.txt"

    # --- Info.plist ---------------------------------------------------------------------------
    sed -e "s|__VERSION__|$version|g" \
        -e "s|__BUILD__|$build|g" \
        -e "s|__SPARKLE_PUBLIC_KEY__|$sparkle_key|g" \
        "$root/Packaging/Info.plist" > "$app/Contents/Info.plist"

    # The feed, in the app's plist and the nested CLI's, so the updater, the app's check and a
    # headless server run from this bundle all read one feed (`UpdateFeed.url`).
    if [ -n "$feed_url" ]; then
        /usr/libexec/PlistBuddy -c "Set :SUFeedURL $feed_url" "$app/Contents/Info.plist"
        echo "==> note: this bundle updates from $feed_url, not the published feed"
    fi
    if [ -n "$cli_app" ]; then
        local bundled_feed
        bundled_feed="$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$app/Contents/Info.plist")"
        /usr/libexec/PlistBuddy -c "Add :SUFeedURL string $bundled_feed" "$cli_app/Contents/Info.plist"
    fi

    # --- The icon -----------------------------------------------------------------------------
    #
    # Every size Finder, the Dock and Spotlight ask for. A bundle missing one falls back to a
    # scaled version of another, which looks visibly wrong at small sizes.
    local icon_source="$root/Artwork/Icons/macos/dock-icon.png"
    if [ -f "$icon_source" ]; then
        local iconset size
        iconset="$(dirname "$app")/AppIcon.iconset"
        rm -rf "$iconset"; mkdir -p "$iconset"
        for size in 16 32 128 256 512; do
            sips -z $size $size "$icon_source" --out "$iconset/icon_${size}x${size}.png" >/dev/null 2>&1
            sips -z $((size * 2)) $((size * 2)) "$icon_source" \
                --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null 2>&1
        done
        iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns" 2>/dev/null || \
            echo "==> note: icon conversion failed; the bundle will use the generic icon"
        rm -rf "$iconset"
    fi

    # Proves both plists are well-formed and carry the version intended. A malformed Info.plist
    # produces an app that will not launch, with no useful message.
    local bundled
    bundled="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
    if [ "$bundled" != "$version" ]; then
        echo "error: the bundle reports $bundled but Packaging/VERSION says $version" >&2
        return 1
    fi
    if [ -n "$cli_app" ]; then
        bundled="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$cli_app/Contents/Info.plist")"
        if [ "$bundled" != "$version" ]; then
            echo "error: the CLI bundle reports $bundled but Packaging/VERSION says $version" >&2
            return 1
        fi
    fi
}
