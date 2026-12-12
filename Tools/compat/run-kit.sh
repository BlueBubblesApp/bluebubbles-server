#!/bin/bash
#  run-kit.sh
#  Runs a compatibility kit on the Mac it was copied to. Installed into each kit as run.sh.
#
#  The kit was built on another Mac (Tools/compat/kit.py). This proves its products LOAD and
#  RUN here, which no build machine can show: dyld binds every symbol a binary names when it
#  is loaded, so a library or a symbol this release lacks fails the first step that loads it,
#  with dyld naming what is missing. Three steps, each recorded under the results directory:
#
#    1. smoke     the start-up check. `bluebubbles-server --help`, which loads the binary and
#                 so binds every symbol it names strongly; then a headless start on a throwaway
#                 support directory, which migrates a fresh `app.db` from empty, with every
#                 connection method and outbound sink switched off, answering one
#                 `GET /api/v1/ping` on 127.0.0.1. Then, when this Mac's Messages database is
#                 readable, a few READ-ONLY requests against it (below).
#    2. tests     the test bundles, one at a time, through the kit's own test host, with a
#                 JUnit file per bundle: every bundle, or with --os-dependent only those
#                 `os-dependent-bundles.txt` lists. A bundle that does not finish in --timeout
#                 seconds is killed and counted as a failure.
#    3. summary   results.txt, one line per step, and the exit status: 0 only if nothing
#                 failed. A step that could not run here is recorded as `skip`, not a failure.
#
#  THE MESSAGES DATABASE READ. The server opens `~/Library/Messages/chat.db` of the user
#  running it, which only a process with Full Disk Access may read. The step asks the
#  server's own `GET /api/v2/server/capabilities` whether it could; when it could not, the
#  step is a skip. When it could, it asks for the chat, handle and message counts and one
#  chat and one message through the v1 query routes, which runs the server's SQL against
#  this release's schema. Only the status code of each answer is recorded: the bodies are
#  read into a temporary file, checked for `"status":200`, and deleted, so no count, name,
#  address or message text reaches the results. Nothing is written to `chat.db`, by
#  construction (CLAUDE.md rule 2).
#
#  RUNS ON A STOCK macOS: bash 3.2, curl, shasum, file and sw_vers, nothing from Xcode, no
#  Python. It does not load `.env`: there is no checkout where it runs.
#
#  The tests read the source tree through an absolute path compiled into them, recorded as
#  `source_root` in KIT.txt. CI checks the commit out there; the VM runner restores it there.
#  A Mac without it can still run the smoke step (--smoke-only).
#
#  Usage:
#     ./run.sh                          smoke, then every test bundle
#     ./run.sh --os-dependent           smoke, then only the OS-dependent bundles
#     ./run.sh --all                    every bundle (the default; overrides --os-dependent)
#     ./run.sh --smoke-only             the binaries start and answer; no tests
#     ./run.sh --bundle BBCoreTests     only that bundle (repeatable)
#     ./run.sh --skip-messages-db       no requests against this Mac's Messages database
#     ./run.sh --results DIR            where results go (default: results/<macOS>-<arch>/)
#     ./run.sh --timeout SECONDS        per test bundle (default 1800)
#     ./run.sh -- --skip SomeSuite      everything after -- goes to Swift Testing

set -euo pipefail

KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PRODUCTS="$KIT/products"
PASSWORD="compat-smoke"
PORT=45871
# Every connection method and every outbound sink, so a smoke start reaches nothing beyond
# this Mac and records no server address anywhere.
DISABLED="app.bluebubbles.proxy.lan,app.bluebubbles.proxy.dynamic-dns,app.bluebubbles.proxy.ngrok"
DISABLED="$DISABLED,app.bluebubbles.proxy.cloudflare,app.bluebubbles.proxy.zrok"
DISABLED="$DISABLED,app.bluebubbles.proxy.tailscale,app.bluebubbles.sink.push"
DISABLED="$DISABLED,app.bluebubbles.sink.webhooks,app.bluebubbles.sink.ntfy"

results=""
smoke=1
tests=1
messages_db=1
os_dependent=0
limit=1800
bundles=()
testing_args=()

usage() { awk 'NR == 1 { next } /^#/ { sub(/^#[ ]?[ ]?/, ""); print; next } { exit }' "$0"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
say() { printf '==> %s\n' "$*" >&2; }

while [ $# -gt 0 ]; do
    case "$1" in
        --results) results="${2:?--results needs a directory}"; shift 2 ;;
        --smoke-only) tests=0; shift ;;
        --skip-smoke) smoke=0; shift ;;
        --skip-messages-db) messages_db=0; shift ;;
        --os-dependent) os_dependent=1; shift ;;
        --all) os_dependent=0; shift ;;
        --bundle) bundles+=("${2:?--bundle needs a name}"); shift 2 ;;
        --timeout) limit="${2:?--timeout needs seconds}"; shift 2 ;;
        --port) PORT="${2:?--port needs a number}"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        --) shift; testing_args=("$@"); break ;;
        *) die "unknown option $1 (try --help)" ;;
    esac
done

[ -f "$KIT/KIT.txt" ] || die "no KIT.txt beside this script; this is not a kit"
kit_value() { awk -v key="$1" '$1 == key { $1 = ""; sub(/^ +/, ""); print; exit }' "$KIT/KIT.txt"; }

version="$(sw_vers -productVersion)"
host_arch="$(uname -m)"
if [ "$host_arch" = "x86_64" ] && [ "$(sysctl -in sysctl.proc_translated 2>/dev/null || echo 0)" = "1" ]; then
    host_arch="arm64"
fi
[ -n "$results" ] || results="$KIT/results/macos-$version-$(kit_value slices | tr ' ' '+')-on-$host_arch"
mkdir -p "$results"
summary="$results/results.txt"
: > "$summary"

# ---------------------------------------------------------------------------------------
# Which slice runs, and how.
# ---------------------------------------------------------------------------------------

slices="$(kit_value slices)"
launcher=()
case " $slices " in
    *" $host_arch "*) ;;
    *" x86_64 "*)
        # The kit's own host is universal, and exits 64 with no arguments: a run that gets
        # that far proves Rosetta translated it.
        rosetta=0
        arch -x86_64 "$PRODUCTS/compat-test-host" > /dev/null 2>&1 || rosetta=$?
        if [ "$host_arch" = "arm64" ] && [ "$rosetta" -eq 64 ]; then
            launcher=(arch -x86_64)
        else
            die "the kit is $slices, this Mac runs $host_arch, and Rosetta is not available"
        fi
        ;;
    *) die "the kit is $slices and this Mac runs $host_arch" ;;
esac

{
    echo "# Written by run.sh."
    echo "macos_version   $version"
    echo "macos_build     $(sw_vers -buildVersion)"
    echo "machine         $(uname -m)"
    echo "runs_as         ${launcher[*]:-native} $slices"
    echo "xcode           $(xcode-select -p 2>/dev/null || echo none)"
    echo "date            $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    echo
    cat "$KIT/KIT.txt"
} > "$results/environment.txt"
say "macOS $version on $(uname -m), running the $slices kit ${launcher[*]:+under Rosetta}"
say "kit: $(kit_value commit), built with $(kit_value xcode)"

failures=0
record() {
    printf '%-44s %s\n' "$1" "$2" >> "$summary"
    case "$2" in
        pass*) printf '  ok    %s\n' "$1" >&2 ;;
        skip*) printf '  skip  %s: %s\n' "$1" "${2#skip: }" >&2 ;;
        *) printf '  FAIL  %s: %s\n' "$1" "$2" >&2; failures=$((failures + 1)) ;;
    esac
}

# One request to the smoke server, recording only its status code. The body goes to a file
# that is checked for the v1 envelope's `"status":200` and deleted at once: it holds whatever
# this Mac's Messages database holds, and none of that belongs in the results.
#   read_only_request LABEL METHOD PATH [JSON BODY]
read_only_request() {
    local label="$1" method="$2" path="$3" body="${4:-}" scratch code
    scratch="$(mktemp "${TMPDIR:-/tmp}/bb-compat-read.XXXXXX")"
    if [ -n "$body" ]; then
        code="$(curl -s -m 30 -o "$scratch" -w '%{http_code}' -X "$method" \
            -H 'Content-Type: application/json' --data "$body" \
            "http://127.0.0.1:$PORT$path?password=$PASSWORD" || true)"
    else
        code="$(curl -s -m 30 -o "$scratch" -w '%{http_code}' -X "$method" \
            "http://127.0.0.1:$PORT$path?password=$PASSWORD" || true)"
    fi
    if [ "$code" = "200" ] && grep -Eq '"status" *: *200' "$scratch"; then
        record "messages db: $label" "pass"
    else
        record "messages db: $label" "answered ${code:-nothing}"
    fi
    rm -f "$scratch"
}

# Runs a command in DIR with its output in LOG, killing it after BOUND seconds. Sets
# `status`, `timed_out` and `seconds`. A polling loop rather than a sleeping watcher, so
# nothing outlives the command.
run_bounded() {
    local log="$1" bound="$2" dir="$3" pid elapsed=0
    shift 3
    ( cd "$dir" && exec "$@" ) > "$log" 2>&1 &
    pid=$!
    timed_out=0
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$elapsed" -ge "$bound" ]; then
            kill -TERM "$pid" 2>/dev/null || true
            sleep 5
            kill -KILL "$pid" 2>/dev/null || true
            timed_out=1
            break
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
    status=0
    wait "$pid" || status=$?
    seconds="$elapsed"
}

# ---------------------------------------------------------------------------------------
# 1. Smoke
# ---------------------------------------------------------------------------------------

if [ "$smoke" -eq 1 ]; then
    say "Smoke"
    run_bounded "$results/smoke-help.log" 60 "$KIT" ${launcher[@]+"${launcher[@]}"} \
        "$PRODUCTS/bluebubbles-server" --help
    if [ "$status" -eq 0 ]; then record "smoke: bluebubbles-server --help" "pass"
    else record "smoke: bluebubbles-server --help" "exit $status (see smoke-help.log)"; fi

    support="$(mktemp -d "${TMPDIR:-/tmp}/bb-compat-support.XXXXXX")"
    BB_SUPPORT_DIRECTORY="$support" ${launcher[@]+"${launcher[@]}"} \
        "$PRODUCTS/bluebubbles-server" serve --config "$support/none.yml" \
        --set "password=$PASSWORD" --set "socket_port=$PORT" --set enable_private_api=false \
        --set "disabled_services=$DISABLED" > "$results/smoke-serve.log" 2>&1 &
    server=$!
    answer=""
    for _ in $(seq 1 60); do
        kill -0 "$server" 2>/dev/null || break
        code="$(curl -s -m 5 -o "$results/smoke-ping.json" -w '%{http_code}' \
            "http://127.0.0.1:$PORT/api/v1/ping?password=$PASSWORD" || true)"
        if [ "$code" = "200" ]; then answer="$code"; break; fi
        sleep 1
    done
    if [ "$answer" = "200" ] && grep -q '"pong"' "$results/smoke-ping.json"; then
        record "smoke: headless start answers ping" "pass"
    else
        record "smoke: headless start answers ping" "no answer (see smoke-serve.log)"
    fi

    # This Mac's own Messages database, read-only, while the server is up. The server says
    # whether it could open it; only the yes or no is kept from that answer.
    if [ "$answer" = "200" ] && [ "$messages_db" -eq 1 ]; then
        capabilities="$(mktemp "${TMPDIR:-/tmp}/bb-compat-read.XXXXXX")"
        code="$(curl -s -m 30 -o "$capabilities" -w '%{http_code}' \
            "http://127.0.0.1:$PORT/api/v2/server/capabilities?password=$PASSWORD" || true)"
        readable=0
        grep -Eq '"message_database_readable" *: *true' "$capabilities" && readable=1
        rm -f "$capabilities"
        if [ "$code" != "200" ]; then
            record "messages db: server/capabilities" "answered ${code:-nothing}"
        elif [ "$readable" -eq 0 ]; then
            record "messages db: read-only requests" \
                "skip: the server cannot read ~/Library/Messages/chat.db here (no Full Disk Access, or no database)"
        else
            read_only_request "chat/count" GET /api/v1/chat/count
            read_only_request "handle/count" GET /api/v1/handle/count
            read_only_request "message/count" GET /api/v1/message/count
            read_only_request "chat/query (1, with its last message)" POST /api/v1/chat/query \
                '{"limit":1,"offset":0,"with":["participants","lastmessage"],"sort":"lastmessage"}'
            read_only_request "message/query (1, with chat, handle, attachments)" POST \
                /api/v1/message/query \
                '{"limit":1,"offset":0,"with":["handle","chat","attachment"],"sort":"DESC"}'
        fi
    fi

    if kill -0 "$server" 2>/dev/null; then
        kill -TERM "$server" 2>/dev/null || true
        for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$server" 2>/dev/null || break; sleep 1; done
        kill -KILL "$server" 2>/dev/null || true
    fi
    wait "$server" 2>/dev/null || true
    rm -rf "$support"
fi

# ---------------------------------------------------------------------------------------
# 2. Tests
# ---------------------------------------------------------------------------------------

if [ "$tests" -eq 1 ]; then
    root="$(kit_value source_root)"
    if [ ! -f "$root/Package.swift" ]; then
        record "tests: source root" "missing: the tests read $root, which has no Package.swift"
    else
        scope="every bundle"
        if [ ${#bundles[@]} -gt 0 ]; then
            scope="the bundles named"
        elif [ "$os_dependent" -eq 1 ]; then
            # The list's first word per line; `#` starts a comment. A name the kit has no
            # bundle for is recorded below as "no such bundle", not skipped.
            [ -f "$KIT/os-dependent-bundles.txt" ] || die "no os-dependent-bundles.txt in this kit"
            while read -r name _; do
                case "$name" in ''|'#'*) continue ;; esac
                bundles+=("$name")
            done < "$KIT/os-dependent-bundles.txt"
            scope="the OS-dependent bundles (os-dependent-bundles.txt)"
        else
            for path in "$PRODUCTS"/*.xctest; do
                bundles+=("$(basename "$path" .xctest)")
            done
        fi
        say "Tests: ${#bundles[@]} bundle(s), $scope, at most ${limit}s each"
        printf 'tests_run       %s\n' "$scope" >> "$results/environment.txt"
        for name in "${bundles[@]}"; do
            binary="$PRODUCTS/$name.xctest/Contents/MacOS/$name"
            if [ ! -f "$binary" ]; then
                record "test: $name" "no such bundle"
                continue
            fi
            # The working directory is the source root, as it is under `swift test`.
            run_bounded "$results/$name.log" "$limit" "$root" \
                ${launcher[@]+"${launcher[@]}"} "$PRODUCTS/compat-test-host" \
                --test-bundle-path "$binary" ${testing_args[@]+"${testing_args[@]}"} \
                --xunit-output "$results/$name.xml" "$binary" --testing-library swift-testing
            outcome="$(grep -E 'Test run with [0-9]+ tests?' "$results/$name.log" | tail -1 || true)"
            if [ "$timed_out" -eq 1 ]; then
                record "test: $name" "timed out after ${seconds}s"
            elif [ "$status" -eq 0 ]; then
                record "test: $name" "pass (${seconds}s) ${outcome#* }"
            else
                record "test: $name" "exit $status (${seconds}s) ${outcome#* }"
            fi
        done
    fi
fi

# ---------------------------------------------------------------------------------------
# 3. Summary
# ---------------------------------------------------------------------------------------

say "Results: $results"
if [ "$failures" -gt 0 ]; then
    say "$failures failure(s); each log is beside results.txt"
    exit 1
fi
say "Everything passed"
