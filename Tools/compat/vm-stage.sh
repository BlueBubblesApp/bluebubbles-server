#!/bin/bash
#  vm-stage.sh
#  Put a compatibility kit into the VM shares, so a Sonoma, Sequoia or Tahoe VM can run the
#  test products this Mac built.
#
#  No hosted CI image runs macOS 14 any more, and this Mac is newer than every release the
#  server supports, so the VMs are the one place the floor is exercised. A VM has no checkout
#  and, as often as not, no Xcode: it gets a kit (Tools/compat/kit.py) and a runner that needs
#  only a stock macOS. Same pattern as the header dumps (Tools/private-api/vm-share.sh), in a
#  `compat/` folder of its own beside them:
#
#     <root>/<Release>/compat/compat-vm.sh   the runner, with its release check
#     <root>/<Release>/compat/kit.tar.gz     the kit, with the source tree the tests read
#     <root>/<Release>/compat/BUNDLE.txt     which commit, and the archive's sha256
#     <root>/<Release>/compat/README.md      what to do, for a human in the VM
#     <root>/<Release>/compat/output/        cleared; results land here
#
#  THE BUILD IS RELOCATED, which is what makes a kit usable in a VM at all. Tests find the
#  checkout through `#filePath`, an absolute path the compiler writes in, so the kit is built
#  from a copy of the tracked files at /Users/Shared/bluebubbles-compat/src, a path every Mac
#  has and any user can write. The runner restores the copy to that same path in the VM. The
#  copy, its build (several GB, kept so the next stage is incremental) and the archive stay
#  under /Users/Shared/bluebubbles-compat on this Mac; delete that directory to reclaim them.
#
#  One archive serves every release: it is hard-linked into each folder when the share is on
#  this volume, and copied otherwise.
#
#  Usage:
#     Tools/compat/vm-stage.sh Sonoma Sequoia     build, then stage for those releases
#     Tools/compat/vm-stage.sh                    every release folder already under <root>
#     Tools/compat/vm-stage.sh --root DIR ...     a share root other than $BB_VM_SHARE
#     Tools/compat/vm-stage.sh --skip-build ...   stage the last build again
#     Tools/compat/vm-stage.sh --list             what is staged, and any results
#
#  <root> is $BB_VM_SHARE (loaded from .env), or ~/VM Shared when that is unset, exactly as
#  for vm-share.sh.

# shellcheck source=../private-api/lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/../private-api" && pwd)/lib.sh"

COMPAT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STAGE=/Users/Shared/bluebubbles-compat

root="$(pa_share_root)"
list_only=0
skip_build=0
releases=()

while [ $# -gt 0 ]; do
    case "$1" in
        --root) root="${2:?--root needs a directory}"; shift 2 ;;
        --list) list_only=1; shift ;;
        --skip-build) skip_build=1; shift ;;
        -h|--help) pa_usage "$0"; exit 0 ;;
        -*) pa_die "unknown option $1 (try --help)" ;;
        *) releases+=("$1"); shift ;;
    esac
done

## The macOS major each release folder is for; compat-vm.sh derives the same mapping from
## its folder's name, and refuses a VM that does not match.
release_major() {
    case "$1" in
        Sonoma)  printf '14\n' ;;
        Sequoia) printf '15\n' ;;
        Tahoe)   printf '26\n' ;;
        *)       printf '\n' ;;
    esac
}

# ---------------------------------------------------------------------------
# --list
# ---------------------------------------------------------------------------

if [ "$list_only" = 1 ]; then
    [ -d "$root" ] || pa_die "no share root at $root.
       $(pa_share_root_help)"
    pa_info "share root: $root"
    for dir in "$root"/*/compat; do
        [ -d "$dir" ] || continue
        release="$(basename "$(dirname "$dir")")"
        commit="-"
        [ -f "$dir/BUNDLE.txt" ] && commit="$(awk '$1=="commit"{print $2}' "$dir/BUNDLE.txt")"
        pa_info ""
        pa_info "$release: kit from commit $commit"
        found=0
        for summary in "$dir"/output/*/results.txt; do
            [ -f "$summary" ] || continue
            found=1
            # A `skip` is a step that could not run there (no Full Disk Access for the
            # Messages database read), not a failure; it is listed with the failures.
            pa_info "  $(basename "$(dirname "$summary")"): $(grep -Ecv ' (pass|skip)' "$summary" || true) failure(s) of $(wc -l < "$summary" | tr -d ' ')"
            grep -v ' pass' "$summary" | sed 's/^/    /' >&2 || true
        done
        [ "$found" = 1 ] || pa_info "  no results yet"
    done
    exit 0
fi

# ---------------------------------------------------------------------------
# Which folders
# ---------------------------------------------------------------------------

if [ ${#releases[@]} -eq 0 ]; then
    [ -d "$root" ] || pa_die "no share root at $root, and no release named.
       $(pa_share_root_help)"
    for dir in "$root"/*/; do
        [ -n "$(release_major "$(basename "$dir")")" ] && releases+=("$(basename "$dir")")
    done
    [ ${#releases[@]} -gt 0 ] || pa_die "no release folders under $root. Name one: Sonoma Sequoia"
fi
for release in "${releases[@]}"; do
    [ -n "$(release_major "$release")" ] || pa_die "'$release' is not a release I know (Sonoma,
       Sequoia, Tahoe). The folder name is what compat-vm.sh checks the VM against."
done

# ---------------------------------------------------------------------------
# The kit, once
# ---------------------------------------------------------------------------

pa_step "Building the kit from a copy of the tree at $STAGE/src"
build_args=(--out "$STAGE/kit" --source-root "$STAGE/src" --scratch-path "$STAGE/build"
            --bundle-source)
[ "$skip_build" = 1 ] && build_args+=(--skip-build)
python3 "$COMPAT_DIR/kit.py" "${build_args[@]}"

pa_step "Archiving"
rm -f "$STAGE/kit.tar.gz"
tar -czf "$STAGE/kit.tar.gz" -C "$STAGE" kit
sha="$(shasum -a 256 "$STAGE/kit.tar.gz" | awk '{print $1}')"
size="$(du -h "$STAGE/kit.tar.gz" | awk '{print $1}')"
commit="$(awk '$1=="commit"{print $2}' "$STAGE/kit/KIT.txt")"
pa_info "  kit.tar.gz  $size, sha256 $sha, commit $commit"

# ---------------------------------------------------------------------------
# Each folder
# ---------------------------------------------------------------------------

for release in "${releases[@]}"; do
    major="$(release_major "$release")"
    share="$root/$release/compat"
    pa_step "$release (macOS $major) - $share"
    mkdir -p "$share"
    rm -f "$share/kit.tar.gz"
    ln "$STAGE/kit.tar.gz" "$share/kit.tar.gz" 2>/dev/null || cp "$STAGE/kit.tar.gz" "$share/kit.tar.gz"
    cp "$COMPAT_DIR/compat-vm.sh" "$share/compat-vm.sh"
    chmod +x "$share/compat-vm.sh"
    # A previous run's results describe a different kit, and nothing in them would say so.
    if [ -d "$share/output" ]; then
        pa_warn "clearing previous results in $release/compat/output/"
        rm -rf "$share/output"
    fi
    mkdir -p "$share/output"

    {
        echo "# Written by Tools/compat/vm-stage.sh. Do not edit."
        echo "#"
        echo "# compat-vm.sh checks kit_sha256 against kit.tar.gz and refuses to run if they"
        echo "# disagree, then copies this file into the results."
        echo
        echo "release         $release"
        echo "macos_major     $major"
        echo "commit          $commit"
        echo "built           $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
        echo "built_on        macOS $(pa_macos_version) ($(pa_macos_build)), $(pa_arch)"
        echo "kit_sha256      $sha"
        echo "source_root     $STAGE/src"
    } > "$share/BUNDLE.txt"

    cat > "$share/README.md" <<README
# Compatibility run: macOS $release

Run this **inside the $release VM**, not on the host. It needs no Xcode and no checkout.

\`\`\`bash
bash compat-vm.sh --check        # preflight only: the release, the archive, the disk
bash compat-vm.sh                # start-up check, then the OS-dependent test bundles
bash compat-vm.sh --all          # start-up check, then every test bundle
bash compat-vm.sh --smoke-only   # only the start-up check
\`\`\`

It unpacks the kit to \`$STAGE\` on the VM's own disk (about 4 GB), then runs it.
Results land in \`output/\` in this folder, which is the host's
\`<share root>/$release/compat/output\`. On the host:

\`\`\`bash
Tools/compat/vm-stage.sh --list
\`\`\`

## What it does

- **The start-up check.** Starts \`bluebubbles-server --help\`, which loads the binary and
  binds every symbol it names; then a headless server on a throwaway support directory,
  which migrates a fresh \`app.db\`, with every connection method and outbound sink switched
  off, and asks it for \`GET /api/v1/ping\` on 127.0.0.1. It sends no message and reaches
  nothing off this VM.
- **This VM's Messages database, read-only, when it can.** With the server up, it asks
  whether the server could open \`~/Library/Messages/chat.db\`. If so, it asks for the chat,
  handle and message counts and for one chat and one message through the v1 query routes,
  and records only each answer's status code. The answers themselves are deleted unread.
  If not, the step is recorded as \`skip\`, which is not a failure.
- **The test bundles** with the test host in the kit, one at a time, writing a log and a
  JUnit file for each: by default only those in the kit's \`os-dependent-bundles.txt\`, each
  listed there with the reason its result can depend on the release; \`--all\` for every one.

## Full Disk Access, for the Messages database step

The server reads \`chat.db\` only with Full Disk Access, and a command started from a
terminal is judged by the terminal app. To let the step run, in this VM open System
Settings > Privacy & Security > Full Disk Access and turn on the terminal app you run
\`compat-vm.sh\` from (Terminal, unless you use another). Without it everything else runs as
before and the step says \`skip\`. To leave the database alone even with it granted:
\`bash compat-vm.sh --skip-messages-db\`.

A test that needs a developer tool this VM lacks (\`python3\`, \`swift\`, \`git\` without the
command line tools) fails for that reason, and its log says so. Read the log before reading
anything into such a failure.

Commit \`$commit\`. Written $(date -u '+%Y-%m-%d') by \`Tools/compat/vm-stage.sh\`.
README
    pa_info "  kit.tar.gz, compat-vm.sh, BUNDLE.txt, README.md; output/ cleared"
done

pa_info ""
pa_info "Next, in each VM: open the shared folder's compat/ directory, then"
pa_info "  bash compat-vm.sh"
pa_info "Then, here:"
pa_info "  Tools/compat/vm-stage.sh --list"
