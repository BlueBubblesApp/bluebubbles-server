#!/bin/bash
#  local-gate.sh
#  Local pre-push gate mirroring `.github/workflows/swift-gate.yml` without overwriting the
#  plain `.build` cache.
#
#  Usage:
#     Tools/ci/local-gate.sh                  # classify scope against `master`, run matching checks
#     Tools/ci/local-gate.sh --base <ref>     # classify scope against another base ref
#     Tools/ci/local-gate.sh --full           # run every Swift check and send-probe regardless of diff
#     Tools/ci/local-gate.sh --periphery      # also run Tools/periphery/scan.sh at the end
#
#  Optimizations shared with CI:
#     - Builds into `--scratch-path .build/strict` so plain `swift build` stays incremental.
#     - Runs Phase 0 tooling checks before compiling Swift.
#     - Skips the Swift build on pure docs/media branches and skips `Tools/send-probe` when its
#       inputs did not change (via `Tools/ci/pr-scope.py --base`), unless `--full` is passed.
#     - Partitions `swift test` into the same 18 parallel-safe targets plus `--no-parallel` for
#       the remaining timing-sensitive suites.
#     - Calls `$BIN_PATH/bb-docs` and `$BIN_PATH/bb-openapi` directly instead of `swift run`.
#
#  It loads no `.env`: nothing here signs or reads credentials.

set -euo pipefail

base_ref="master"
full=0
run_periphery=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --base)
            if [ "$#" -lt 2 ]; then
                echo "local-gate: --base requires a git ref" >&2
                exit 2
            fi
            base_ref="$2"
            shift 2
            ;;
        --full)
            full=1
            shift
            ;;
        --periphery)
            run_periphery=1
            shift
            ;;
        -h|--help)
            sed -n '2,22p' "$0" | sed 's/^# \{0,2\}//'
            exit 0
            ;;
        *)
            echo "local-gate: unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

root="$(git rev-parse --show-toplevel)"
cd "$root"

step() {
    printf '\n==> %s\n' "$1"
}

step "Phase 0 tooling"
python3 Tools/ci/pr-scope.py --self-test
python3 Tools/ci/workflow-policy.py --self-test
python3 Tools/ci/workflow-policy.py
python3 Tools/ci/cla.py --self-test
python3 Tools/ci/version-agreement.py --self-test
python3 Tools/ci/version-agreement.py
python3 Tools/package-graph/check.py --self-test
python3 Tools/package-graph/affected-tests.py --self-test
python3 Tools/deps/update.py --self-test
python3 Tools/private-api/compare-releases.py --self-test
python3 Tools/private-api/compare-releases.py --check-dumps
python3 Tools/private-api/compare-releases.py --matrix --check
python3 Tools/chatdb-fixtures/generate.py --self-test

if command -v node >/dev/null 2>&1; then
    node Tools/conformance-recorder/selftest.mjs
else
    echo "local-gate: node not on PATH; skipped conformance-recorder selftest"
fi

if command -v shellcheck >/dev/null 2>&1; then
    find Packaging Tools -name '*.sh' -not -path '*/.build/*' -print0 \
        | xargs -0 shellcheck -x --source-path=SCRIPTDIR
    find Tools/hooks -type f -print0 \
        | xargs -0 shellcheck -x --source-path=SCRIPTDIR
else
    echo "local-gate: shellcheck not on PATH; skipped shell lint"
fi

if command -v ruff >/dev/null 2>&1; then
    ruff check Tools --exclude '**/.build' --select E9,F,B,SIM115
else
    echo "local-gate: ruff not on PATH; skipped Python lint"
fi

if command -v actionlint >/dev/null 2>&1; then
    actionlint
else
    echo "local-gate: actionlint not on PATH; skipped workflow shell lint"
fi

run_swift="true"
run_send_probe="true"
if [ "$full" -eq 0 ]; then
    scope_output="$(python3 Tools/ci/pr-scope.py --base "$base_ref")"
    while IFS='=' read -r key value; do
        case "$key" in
            run_swift) run_swift="$value" ;;
            run_send_probe) run_send_probe="$value" ;;
        esac
    done <<< "$scope_output"
fi

if [ "$run_swift" != "true" ]; then
    echo
    echo "local-gate: scope against $base_ref is docs/media only; skipped Swift build and tests (pass --full to force)."
    exit 0
fi

step "swift-format and package graph"
swift format lint --strict --recursive Sources Tests Helper
python3 Tools/package-graph/check.py

STRICT=(-Xswiftc -warnings-as-errors -Xswiftc -Wwarning -Xswiftc DeprecatedDeclaration)

step "Strict build (.build/strict)"
swift build --scratch-path .build/strict --only-use-versions-from-resolved-file --build-tests "${STRICT[@]}"
BIN_PATH="$(swift build --scratch-path .build/strict --show-bin-path "${STRICT[@]}")"

step "Static macOS 14 floor check"
python3 Tools/compat/check.py --self-test
python3 Tools/compat/check.py --bin-path "$BIN_PATH"

step "Tests (parallel pure targets, then --no-parallel for timing-sensitive suites)"
PARALLEL='^(SourcePolicyTests|BBAppStoreTests|BBBuiltInsTests|BBDocsTests|BBGenmojiTests|BBHTTPAPITests|BBHTTPClientTests|BBLicenseModelTests|BBMediaTests|BBMetricsTests|BBOpenAPITests|BBParityTests|BBPrivateAPICatalogTests|BBSerializationTests|BBShortcutsTests|BBUpdatesTests|BlueBubblesServerTests|CompatibilityTests)\.'
swift test --scratch-path .build/strict --skip-build --filter "$PARALLEL" "${STRICT[@]}"
swift test --scratch-path .build/strict --skip-build --skip "$PARALLEL" --no-parallel "${STRICT[@]}"

step "Generated docs and OpenAPI artifacts (direct binary calls)"
"$BIN_PATH/bb-docs" check
"$BIN_PATH/bb-openapi" infer-schemas --check
"$BIN_PATH/bb-openapi" emit --check
"$BIN_PATH/bb-openapi" coverage --check

step "Out-of-tree tool packages"
echo "==> Tools/observation-probe"
swift build --package-path Tools/observation-probe
if [ "$run_send_probe" = "true" ]; then
    echo "==> Tools/send-probe"
    swift build --package-path Tools/send-probe --only-use-versions-from-resolved-file
else
    echo "==> Tools/send-probe (skipped: no changes to send-probe inputs vs $base_ref)"
fi

if [ "$run_periphery" -eq 1 ]; then
    step "Periphery unused-code scan"
    Tools/periphery/scan.sh
fi

echo
echo "local-gate: passed."
