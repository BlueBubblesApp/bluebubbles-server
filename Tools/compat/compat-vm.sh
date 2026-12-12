#!/bin/bash
#  compat-vm.sh
#  Run the compatibility kit inside a macOS VM, from the shared folder vm-stage.sh wrote.
#
#  Run this INSIDE the VM. It unpacks the kit to the VM's own disk (a shared folder is often
#  mounted without the execute bit, and slow), restores the source tree the tests read to the
#  absolute path they were compiled against, runs the kit, and leaves the results back in the
#  shared folder for the host to read.
#
#  WHICH RELEASE IT EXPECTS is taken from the folder above this one: .../Sonoma/compat/ wants
#  macOS 14, .../Sequoia/compat/ 15, .../Tahoe/compat/ 26. A run on the wrong machine is the
#  mistake it guards against: on the host it would test the host and report it as the VM.
#
#  IT IS NOT RUN FROM THE REPOSITORY. `Tools/compat/vm-stage.sh` copies it into a share
#  beside the kit and a BUNDLE.txt naming the commit and the archive's sha256; the preflight
#  refuses an archive that does not match, because results from a half-copied or stale kit
#  look exactly like results from the right one.
#
#  WHAT IT RUNS BY DEFAULT is the release check: the start-up check of the shipped build
#  (launch, a fresh `app.db` migrated from empty, `GET /api/v1/ping` on localhost, and, when
#  the terminal running this has Full Disk Access, a few read-only requests against this
#  VM's own Messages database), then only the test bundles whose result can depend on the
#  release (`os-dependent-bundles.txt`). The pure-logic and source-scanning bundles give the
#  same answer here as on the host, and run on CI before every release; `--all` runs them
#  here too.
#
#  NEEDS ONLY A STOCK macOS: no Xcode, no command line tools, no root. It writes under
#  /Users/Shared/bluebubbles-compat and into this folder's output/, and starts a server that
#  listens on a local port for under a minute, with every connection method and sink off.
#
#  Usage:
#     bash compat-vm.sh                 preflight, unpack, start-up check, OS-dependent bundles
#     bash compat-vm.sh --all           the same with every test bundle
#     bash compat-vm.sh --check         preflight only
#     bash compat-vm.sh --force         run even if this is not the expected release
#     bash compat-vm.sh --smoke-only    passed to the kit, with any other run.sh option

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

step() { printf '==> %s\n' "$*" >&2; }
ok()   { printf '  ok   %s\n' "$*" >&2; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

check_only=0
force=0
subset=--os-dependent
passthrough=()
while [ $# -gt 0 ]; do
    case "$1" in
        --check) check_only=1; shift ;;
        --force) force=1; shift ;;
        --all) subset=--all; shift ;;
        -h|--help) awk 'NR == 1 { next } /^#/ { sub(/^#[ ]?[ ]?/, ""); print; next } { exit }' \
                       "$0"; exit 0 ;;
        *) passthrough+=("$1"); shift ;;
    esac
done

# The repository copy is a template: it has kit.py beside it, and no kit.
if [ -f "$HERE/kit.py" ]; then
    die "this is the repository copy, which is a template, not a runner.
       To build a share:   Tools/compat/vm-stage.sh Sonoma Sequoia
       Then run the copy the share folder gets, from inside the VM."
fi

folder="$(basename "$(dirname "$HERE")")"
case "$folder" in
    Sonoma|sonoma)   expect_major=14; expect_name="Sonoma" ;;
    Sequoia|sequoia) expect_major=15; expect_name="Sequoia" ;;
    Tahoe|tahoe)     expect_major=26; expect_name="Tahoe" ;;
    *)               expect_major=""; expect_name="" ;;
esac

step "Checking this machine"
version="$(sw_vers -productVersion)"
major="${version%%.*}"
arch="$(uname -m)"
printf '       macOS %s (%s), %s\n' "$version" "$(sw_vers -buildVersion)" "$arch" >&2

if [ -z "$expect_major" ]; then
    [ "$force" = 1 ] || die "folder '$folder' names no release I know (Sonoma, Sequoia, Tahoe).
       Run it from <share>/<Release>/compat/, or pass --force."
    warn "folder '$folder' names no release; continuing because --force."
elif [ "$major" != "$expect_major" ]; then
    [ "$force" = 1 ] || die "this is macOS $version, but this folder is for $expect_name (macOS $expect_major).
       Are you running it on the host by mistake? Pass --force to run it anyway."
    warn "this is macOS $version, not $expect_name; continuing because --force."
else
    ok "macOS $major is $expect_name, which is what this folder is for"
fi

if [ "$arch" = "x86_64" ] && [ "$(sysctl -in sysctl.proc_translated 2>/dev/null || echo 0)" = "1" ]; then
    die "running under Rosetta. Open a native Terminal and run this again."
fi

bundle="$HERE/BUNDLE.txt"
[ -f "$bundle" ] || die "no BUNDLE.txt beside this script; re-run Tools/compat/vm-stage.sh on the host"
value() { awk -v key="$1" '$1 == key { print $2; exit }' "$bundle"; }
want_sha="$(value kit_sha256)"
source_root="$(value source_root)"
commit="$(value commit)"
[ -f "$HERE/kit.tar.gz" ] || die "no kit.tar.gz beside this script"

step "Checking the kit (commit $commit)"
have_sha="$(shasum -a 256 "$HERE/kit.tar.gz" | awk '{print $1}')"
[ "$have_sha" = "$want_sha" ] || die "kit.tar.gz does not match BUNDLE.txt (sha256 $have_sha, expected
       $want_sha). It is stale or still copying; re-run vm-stage.sh on the host."
ok "kit.tar.gz matches BUNDLE.txt"

case "$source_root" in
    /Users/Shared/*/src) ;;
    *) die "BUNDLE.txt names source_root '$source_root', which is not under /Users/Shared" ;;
esac
stage="$(dirname "$source_root")"
free_kb="$(df -k /Users/Shared | awk 'NR == 2 { print $4 }')"
[ "$free_kb" -gt 8000000 ] || die "under 8 GB free on the VM's disk; the kit unpacks to about 4 GB"
ok "$((free_kb / 1048576)) GB free for $stage"

if [ "$check_only" = 1 ]; then
    step "Preflight passed. Run again without --check to unpack and run."
    exit 0
fi

step "Unpacking to $stage"
rm -rf "$stage/kit" "$source_root"
mkdir -p "$stage"
tar -xzf "$HERE/kit.tar.gz" -C "$stage"
mv "$stage/kit/src" "$source_root"
ok "kit at $stage/kit, source tree at $source_root"

results="$HERE/output/macos-$version-$arch"
rm -rf "$results"
mkdir -p "$results"
cp "$bundle" "$results/BUNDLE.txt"

step "Running the kit"
status=0
"$stage/kit/run.sh" --results "$results" "$subset" ${passthrough[@]+"${passthrough[@]}"} || status=$?

step "Results are in $results, which the host reads as"
printf '       <share root>/%s/compat/output/%s\n' "$folder" "$(basename "$results")" >&2
exit "$status"
