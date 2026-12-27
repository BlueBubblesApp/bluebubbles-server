#!/usr/bin/env python3
"""compare-releases.py: what moved between two macOS releases, for the selectors we call.

This is the analysis behind `docs/MACOS_COMPATIBILITY.md`, checked in so it can be re-run
rather than reconstructed. Point it at two header
directories; it reads every Objective-C selector the helpers actually dispatch and reports
which ones diverge.

    ./compare-releases.py                                  # 15.6.1 vs 26.6.2, the default pair
    ./compare-releases.py docs/headers/macos-14.7 docs/headers/macos-26.6.2
    ./compare-releases.py --unresolved                     # selectors no dumped class explains
    ./compare-releases.py --markdown                       # a table to paste into the doc
    ./compare-releases.py --matrix                         # ALL releases at once, by category
    ./compare-releases.py --matrix --write                 # ...into docs/MACOS_COMPATIBILITY.md
    ./compare-releases.py --matrix --check                 # fail if that section is stale
    ./compare-releases.py --check-dumps                    # every release dumps every class
    ./compare-releases.py --self-test                      # the dump check, on a scratch tree

--matrix is the N-way form, and it is what generates `docs/MACOS_COMPATIBILITY.md`. Instead
of two columns it emits one per header directory, grouped by the `hosts.conf` group each
class belongs to, which is the categorization this repository already maintains, so the
document does not invent a second taxonomy that can drift from the first. `--write` puts it
between the selector-matrix markers in that document, and `--check` fails when what is there
differs, which happens whenever a dump or a dispatched selector changes.

--check-dumps holds every `docs/headers/macos-*` directory to `hosts.conf`: each class and
protocol it names has a header there, a `NOT PRESENT` one counting as dumped. A release that
is short FAILS unless each missing name is listed in `docs/headers/pending-dumps.txt`, and a
listed name that has since been dumped fails too, so the list only shrinks. A failure says
how to re-dump that release: through the VM share for a dump that carries a `bundle.txt`,
with `dump-headers.sh` on a Mac running the release for one that does not.

THE ONE THING TO UNDERSTAND BEFORE READING THE OUTPUT
-----------------------------------------------------
"Absent from release X" and "on a class release X never dumped" are DIFFERENT ANSWERS, and
conflating them is the mistake this whole exercise exists to avoid. A missing header is not
evidence of a missing selector. So every selector is reported in one of four buckets, and
`UNCOMPARABLE` is a real result rather than a gap in the report:

    BOTH          present on both sides: nothing to do
    ONLY-<rel>    present on one, absent from the other THOUGH ITS CLASS WAS DUMPED there
    UNCOMPARABLE  its class has no header on one side; the comparison cannot be made
    UNRESOLVED    no dumped class on EITHER side declares it (see --unresolved)

Exit status is 0 unless --strict is passed, in which case any ONLY-* row exits 1: for CI,
once both sides are real runtime dumps.
"""

import argparse
import io
import collections
import os
import re
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))

SOURCE_ROOTS = ["Helper", "Sources/BBPrivateAPI"]

# Literals that look like selectors but are not: JSON keys on the helper's own wire format,
# URL schemes, Foundation methods. Listed rather than pattern-matched, because a heuristic
# here silently drops a real selector the day somebody names one `path`.
NOT_SELECTORS = {
    "mailto:", "tel:", "path", "index", "array", "error", "event", "events", "ping",
    "process", "protocolVersion", "transactionId", "data", "bytes", "action", "clients",
    "registered", "connections", "pid", "attempt", "reason", "app", "detail", "contains",
    "matchType", "unreported", "inboundEvents", "unknown", "none", "nil", "available",
    "helper", "facetime", "unavailable", "legacy", "live", "proactive", "shallow",
    "proactiveorshallow", "TEMP", "backend", "provisioned", "restricted", "sharingDisabled",
    "absoluteString", "UUIDString", "alloc", "description", "init", "count",
}


# --------------------------------------------------------------------------- headers

def parse_header_dir(path):
    """Returns (index: class -> set(selector), present: class -> bool)."""
    index, present = {}, {}
    if not os.path.isdir(path):
        sys.exit(f"error: no header directory at {path}")
    for filename in sorted(os.listdir(path)):
        if not filename.endswith(".h"):
            continue
        name = filename[:-2]
        with open(os.path.join(path, filename), encoding="utf-8", errors="replace") as handle:
            raw = handle.read()
        if "NOT PRESENT" in raw:
            present[name], index[name] = False, set()
            continue
        present[name] = True
        index[name] = parse_declarations(raw)
    return index, present


def parse_declarations(raw):
    """Every selector a header declares: properties (getter and setter) and methods.

    Split on `;` rather than by line, because the two dump formats disagree: the runtime
    dumper writes one declaration per line, and classdump-dyld sometimes packs two onto one.
    A line-anchored regex silently missed `+(id)sharedList;` for exactly that reason.
    """
    text = re.sub(r"^\s*//.*$", "", raw, flags=re.M)
    selectors = set()
    for decl in text.split(";"):
        decl = decl.strip()
        if not decl:
            continue

        if decl.startswith("@property"):
            match = re.match(r"@property\s*(\(([^)]*)\))?\s*(.*)$", decl, re.S)
            if not match:
                continue
            attributes, body = match.group(2) or "", match.group(3)
            name = re.findall(r"([A-Za-z_][A-Za-z0-9_]*)\s*$", body.strip())
            if not name:
                continue
            name = name[0]
            getter = re.search(r"getter\s*=\s*([A-Za-z_][A-Za-z0-9_]*)", attributes)
            setter = re.search(r"setter\s*=\s*([A-Za-z_][A-Za-z0-9_:]*)", attributes)
            selectors.add(getter.group(1) if getter else name)
            if "readonly" not in attributes:
                selectors.add(setter.group(1) if setter
                              else "set" + name[0].upper() + name[1:] + ":")
            continue

        match = re.search(r"([-+])\s*\(([^)]*)\)\s*(.*)$", decl, re.S)
        if not match:
            continue
        body = match.group(3).strip()
        if not body or not re.match(r"[A-Za-z_]", body):
            continue
        if ":" in body:
            # Keyword parts are the identifiers immediately before a `:(`, which is what
            # separates a real parameter from a colon inside a block or protocol type.
            parts = re.findall(r"([A-Za-z_][A-Za-z0-9_]*)\s*:\s*\(", body)
            if not parts:
                parts = re.findall(r"([A-Za-z_][A-Za-z0-9_]*)\s*:", body)
            if parts:
                selectors.add("".join(p + ":" for p in parts))
        else:
            name = re.match(r"([A-Za-z_][A-Za-z0-9_]*)", body)
            if name:
                selectors.add(name.group(1))
    return selectors


# --------------------------------------------------------------------------- sources

LITERAL = re.compile(r'"([A-Za-z_][A-Za-z0-9_]*(?::[A-Za-z0-9_]*)*:?)"')


def collect_selectors(class_names):
    """Every selector-shaped literal in the helper sources, with its call sites.

    Two filters, both structural rather than a denylist, because a denylist silently drops a
    real selector the day somebody names one `path`:

    ONLY FILES THAT DISPATCH. A file with no `IMCoreRuntime.` in it never sends a message to
    IMCore, so its string literals are the helper's own wire vocabulary: `HelperDispatch`'s
    action names, `PrivateAPIClient`'s JSON keys, and they outnumber the real selectors
    three to one. Excluding the file is exact; guessing at the literal is not. The one file
    read without dispatching is the contract's `EvidenceSelectors`, which spells the selectors
    a call site and its capability share, so the call site names a constant and the literal
    lives there.

    NOT CLASS NAMES. `requireClass("IMChat")` names a class, not a selector. Any literal that
    is a class in either dump is dropped for that reason.

    Adjacent literals joined by `+` are concatenated FIRST. IMCore's message initializers are
    twenty-odd keywords long and the source wraps them across three lines; read
    literal-by-literal they look like four unresolved selectors instead of one real one.
    """
    found = collections.defaultdict(list)
    skipped_files = []
    for source_root in SOURCE_ROOTS:
        base = os.path.join(ROOT, source_root)
        for dirpath, _, filenames in os.walk(base):
            for filename in filenames:
                if not filename.endswith((".swift", ".m")):
                    continue
                full = os.path.join(dirpath, filename)
                rel = os.path.relpath(full, ROOT)
                with open(full, encoding="utf-8", errors="replace") as handle:
                    text = handle.read()

                dispatches = "IMCoreRuntime." in text or "objc_getClass" in text
                if not dispatches and "enum EvidenceSelectors" not in text:
                    skipped_files.append(rel)
                    continue

                # Join `"a:" + "b:"` across newlines before anything else looks at it.
                text = re.sub(r'"\s*\+\s*\n?\s*"', "", text)

                for number, line in enumerate(text.split("\n"), 1):
                    stripped = line.lstrip()
                    if stripped.startswith("//") or stripped.startswith("*"):
                        continue
                    for match in LITERAL.finditer(line):
                        value = match.group(1)
                        if len(value) < 3 or value in NOT_SELECTORS:
                            continue
                        if value in class_names:
                            continue
                        found[value].append(f"{rel}:{number}")
    return found, skipped_files


# --------------------------------------------------------------------------- categories

def parse_hosts_conf(path=None):
    """class name -> the hosts.conf group that asks for it.

    The manifest is already the curated answer to "what belongs with what" (`Messages
    tapbacks`, `Messages sendlater`, `FaceTime`) so the matrix reuses it rather than
    inventing a second taxonomy. A second one would drift from this one, and then a reader
    would have to know which was current.

    A class named by several groups keeps the FIRST, so each row appears once.
    """
    path = path or os.path.join(HERE, "hosts.conf")
    groups, current = {}, None
    with open(path, encoding="utf-8") as handle:
        for raw_line in handle:
            line = raw_line.split("#", 1)[0].strip()
            if not line:
                continue
            directive, _, value = line.partition(" ")
            value = value.strip()
            if directive == "group":
                current = value
            elif directive in ("class", "protocol") and current:
                groups.setdefault(value, current)
    return groups


# FOUR states, not three, and the difference between the middle two is the difference
# between "Apple removed a method" and "Apple removed the class it was on", which need
# different fixes. The fourth is the one `docs/headers/README.md` exists to protect: a class
# with no header here was never asked about, and rendering that as absent manufactures a
# finding out of a gap in our own coverage.
CELL_PRESENT = "yes"          # the selector is on a class that is present here
CELL_GONE = "**no**"          # the class is here; this selector is not
CELL_NO_CLASS = "**-**"       # the class itself is not on this release
CELL_UNKNOWN = "?"            # no header for it here; the dump cannot answer


def owning_classes(selector, flats):
    for flat in flats:
        if selector in flat:
            return flat[selector]
    return set()


def render_matrix(labels, indexes, presents, flats, used, out=sys.stdout):
    categories = parse_hosts_conf()

    def cell_for(selector, i):
        if selector in flats[i]:
            return CELL_PRESENT
        owners = owning_classes(selector, flats)
        # A class that WAS dumped here and came back NOT PRESENT is a definite answer, and a
        # different one from a class whose header is simply missing. Both used to render as
        # "?", which threw away the more useful half.
        dumped = [c for c in owners if c in indexes[i]]
        if any(presents[i].get(c) for c in dumped):
            return CELL_GONE
        if dumped:
            return CELL_NO_CLASS
        return CELL_UNKNOWN

    rows_by_category = collections.defaultdict(list)
    for selector in sorted(used):
        owners = owning_classes(selector, flats)
        if not owners:
            continue  # UNRESOLVED: no dump on any side explains it
        cells = [cell_for(selector, i) for i in range(len(labels))]
        category = next(
            (categories[c] for c in sorted(owners) if c in categories), "Uncategorized")
        rows_by_category[category].append((selector, sorted(owners), cells))

    order = list(dict.fromkeys(list(categories.values()) + ["Uncategorized"]))
    for category in order:
        rows = rows_by_category.get(category)
        if not rows:
            continue
        uniform = [r for r in rows if set(r[2]) == {CELL_PRESENT}]
        varied = [r for r in rows if r not in uniform]
        print(f"\n### {category}\n", file=out)
        print(f"{len(rows)} selectors the helpers dispatch; "
              f"**{len(varied)}** differ between releases.\n", file=out)
        if varied:
            print("| Selector | Class | " + " | ".join(labels) + " |", file=out)
            print("|---|---|" + ":-:|" * len(labels), file=out)
            for selector, owners, cells in varied:
                print(f"| `{selector}` | `{'/'.join(owners)}` | "
                      + " | ".join(cells) + " |", file=out)
        if uniform:
            print(f"\n<details><summary>{len(uniform)} present on every release</summary>\n",
                  file=out)
            print(" ".join(f"`{s}`" for s, _, _ in uniform), file=out)
            print("\n</details>", file=out)


# --------------------------------------------------------------------------- compare

def classify(selector, a_flat, b_flat, a_index, b_index):
    """Which bucket a selector falls in, and why.

    The subtlety is UNCOMPARABLE. If a selector is on `IMMessage` in one release and the
    other release has no `IMMessage.h` at all, its absence there says nothing, so it must
    not be reported next to a genuine removal.
    """
    in_a, in_b = a_flat.get(selector), b_flat.get(selector)
    if in_a and in_b:
        return "BOTH", ""
    if in_a and not in_b:
        if not any(cls in b_index for cls in in_a):
            return "UNCOMPARABLE", f"class(es) {'/'.join(sorted(in_a))} not dumped on the other side"
        return "ONLY-A", "/".join(sorted(in_a))
    if in_b and not in_a:
        if not any(cls in a_index for cls in in_b):
            return "UNCOMPARABLE", f"class(es) {'/'.join(sorted(in_b))} not dumped on the other side"
        return "ONLY-B", "/".join(sorted(in_b))
    return "UNRESOLVED", ""


def flatten(index):
    flat = collections.defaultdict(set)
    for cls, selectors in index.items():
        for selector in selectors:
            flat[selector].add(cls)
    return flat


def version_key(directory):
    """Sort macos-14.6.1 before macos-15.6 before macos-26.6.2.

    Numeric, component by component, because a string sort puts 26 before 9 and 15.6 before
    15.10, and macOS went 15 → 26 with nothing in between, so the gap is real and the
    ordering has to survive it.
    """
    name = os.path.basename(directory)
    digits = re.findall(r"\d+", name)
    return [int(d) for d in digits] or [0]


def run_matrix(directories, out=sys.stdout):
    if not directories:
        headers = os.path.join(ROOT, "docs/headers")
        directories = [os.path.join(headers, d) for d in os.listdir(headers)
                       if d.startswith("macos-") and os.path.isdir(os.path.join(headers, d))]
    directories = sorted(
        (d if os.path.isabs(d) else os.path.join(ROOT, d) for d in directories),
        key=version_key)
    labels = [os.path.basename(d).replace("macos-", "") for d in directories]

    indexes, presents = [], []
    for directory in directories:
        index, present = parse_header_dir(directory)
        indexes.append(index)
        presents.append(present)
    flats = [flatten(i) for i in indexes]

    class_names = set()
    for index in indexes:
        class_names |= set(index)
    used, _ = collect_selectors(class_names)

    render_matrix(labels, indexes, presents, flats, used, out=out)
    return 0


# --------------------------------------------------------------------------- the document

MATRIX_DOC = "docs/MACOS_COMPATIBILITY.md"
MATRIX_BEGIN = "<!-- BEGIN SELECTOR MATRIX (Tools/private-api/compare-releases.py --matrix --write) -->"
MATRIX_END = "<!-- END SELECTOR MATRIX -->"
MATRIX_FIX = "python3 Tools/private-api/compare-releases.py --matrix --write"


def rendered_matrix():
    buffer = io.StringIO()
    run_matrix([], out=buffer)
    return buffer.getvalue().strip("\n")


def matrix_section(text):
    """(start, end) of what lies between the markers, or None."""
    begin, end = text.find(MATRIX_BEGIN), text.find(MATRIX_END)
    if begin < 0 or end < begin:
        return None
    return begin + len(MATRIX_BEGIN), end


def write_or_check_matrix(write):
    path = os.path.join(ROOT, MATRIX_DOC)
    with open(path, encoding="utf-8") as handle:
        text = handle.read()
    span = matrix_section(text)
    if span is None:
        print(f"{MATRIX_DOC}: no selector-matrix markers. Fix: put `{MATRIX_BEGIN}` and "
              f"`{MATRIX_END}` around §6's tables.")
        return 1
    wanted = "\n\n" + rendered_matrix() + "\n\n"
    if text[span[0]:span[1]] == wanted:
        print(f"{MATRIX_DOC}: the selector matrix is current.")
        return 0
    if write:
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(text[:span[0]] + wanted + text[span[1]:])
        print(f"Rewrote the selector matrix in {MATRIX_DOC}.")
        return 0
    print(f"{MATRIX_DOC}: the selector matrix differs from the dumps and the helpers' "
          f"selectors. Fix: {MATRIX_FIX}")
    return 1


# --------------------------------------------------------------------------- dump completeness

PENDING = "docs/headers/pending-dumps.txt"


def hosts_names(path):
    """Every class and protocol `hosts.conf` names, with its group, in file order."""
    return parse_hosts_conf(path)


def read_pending(path):
    """(release directory, name) -> line number, for each entry of the pending list."""
    entries = {}
    if not os.path.exists(path):
        return entries
    with open(path, encoding="utf-8") as handle:
        for number, raw_line in enumerate(handle, start=1):
            line = raw_line.split("#", 1)[0].split()
            if len(line) >= 2:
                entries[(line[0], line[1])] = number
    return entries


def redump_command(directory):
    """How the release in `directory` is dumped again, from the provenance it carries."""
    bundle = os.path.join(directory, "bundle.txt")
    release = None
    if os.path.exists(bundle):
        with open(bundle, encoding="utf-8") as handle:
            for line in handle:
                fields = line.split()
                if len(fields) == 2 and fields[0] == "release":
                    release = fields[1]
    if release:
        return (f"Tools/private-api/vm-share.sh {release}, then `bash dump-headers-vm.sh` in "
                f"the {release} VM, then Tools/private-api/import-dump.sh, by hand")
    version = os.path.basename(directory).replace("macos-", "")
    return f"Tools/private-api/dump-headers.sh on a Mac running macOS {version}"


def dump_gaps(headers, hosts_path, pending_path, pending_label=PENDING):
    """(problems, summaries): one problem line per short release or stale pending entry, and
    one summary line per release."""
    names = hosts_names(hosts_path)
    pending = read_pending(pending_path)
    problems, summaries = [], []
    directories = sorted((d for d in os.listdir(headers)
                          if d.startswith("macos-") and os.path.isdir(os.path.join(headers, d))),
                         key=version_key)
    for name in directories:
        directory = os.path.join(headers, name)
        _, present = parse_header_dir(directory)
        missing = [n for n in names if n not in present]
        absent = sum(1 for n in names if present.get(n) is False)
        listed = [n for n in missing if (name, n) in pending]
        unlisted = [n for n in missing if (name, n) not in pending]
        summaries.append(f"{name}: {len(names) - len(missing)} of {len(names)} dumped "
                         f"({absent} NOT PRESENT), {len(listed)} pending")
        if unlisted:
            problems.append(f"{name}: no header for {', '.join(unlisted)}, which hosts.conf "
                            f"names. Fix: re-dump it with {redump_command(directory)}; until "
                            f"then list each as `{name} <Name>` in {pending_label}.")
    for (release, name), number in sorted(pending.items(), key=lambda item: item[1]):
        where = f"{pending_label}:{number}"
        if release not in directories:
            problems.append(f"{where}: `{release}` has no dump directory. Fix: delete the line.")
        elif name not in names:
            problems.append(f"{where}: `{name}` is not in hosts.conf. Fix: delete the line.")
        elif os.path.exists(os.path.join(headers, release, name + ".h")):
            problems.append(f"{where}: {release} has dumped `{name}`. Fix: delete the line.")
    return problems, summaries


def check_dumps():
    problems, summaries = dump_gaps(os.path.join(ROOT, "docs/headers"),
                                    os.path.join(HERE, "hosts.conf"),
                                    os.path.join(ROOT, PENDING))
    for line in summaries + problems:
        print(line)
    return 1 if problems else 0


def self_test():
    failures = []

    def expect(condition, message):
        if not condition:
            failures.append(message)

    with tempfile.TemporaryDirectory() as scratch:
        headers = os.path.join(scratch, "headers")
        hosts = os.path.join(scratch, "hosts.conf")
        pending = os.path.join(scratch, "pending.txt")
        with open(hosts, "w", encoding="utf-8") as handle:
            handle.write("group G\nclass A  # a comment\nclass B\nprotocol C\n")
        files = {
            "macos-14.6.1/A.h": "@interface A\n- (void)a;\n@end\n",
            "macos-14.6.1/B.h": "// B: NOT PRESENT on this release\n",
            "macos-14.6.1/bundle.txt": "release         Sonoma\nmacos_major     14\n",
            "macos-27.0.1/A.h": "@interface A\n@end\n",
        }
        for relative, text in files.items():
            os.makedirs(os.path.dirname(os.path.join(headers, relative)), exist_ok=True)
            with open(os.path.join(headers, relative), "w", encoding="utf-8") as handle:
                handle.write(text)

        problems, summaries = dump_gaps(headers, hosts, pending, "pending.txt")
        text = "\n".join(problems)
        expect(len(problems) == 2, f"two short releases gave {len(problems)} problems:\n{text}")
        expect("macos-14.6.1: no header for C," in text, "Sonoma's missing protocol is not named")
        expect("vm-share.sh Sonoma" in text, "a VM dump's fix does not name its VM share")
        expect("macos-27.0.1: no header for B, C," in text, "the host dump's gaps are not named")
        expect("dump-headers.sh on a Mac running macOS 27.0.1" in text,
               "a host dump's fix does not name dump-headers.sh")
        expect("macos-14.6.1: 2 of 3 dumped (1 NOT PRESENT), 0 pending" in summaries,
               f"a NOT PRESENT header does not count as dumped: {summaries}")

        with open(pending, "w", encoding="utf-8") as handle:
            handle.write("# waiting\nmacos-27.0.1 B\nmacos-27.0.1 C  # next dump\n"
                         "macos-14.6.1 C\n")
        problems, _ = dump_gaps(headers, hosts, pending, "pending.txt")
        expect(problems == [], f"pending entries did not excuse their gaps: {problems}")

        with open(pending, "a", encoding="utf-8") as handle:
            handle.write("macos-14.6.1 A\nmacos-99.0 A\nmacos-27.0.1 Z\n")
        problems, _ = dump_gaps(headers, hosts, pending, "pending.txt")
        text = "\n".join(problems)
        expect("pending.txt:5: macos-14.6.1 has dumped `A`" in text,
               f"a pending entry already dumped is not reported:\n{text}")
        expect("pending.txt:6: `macos-99.0` has no dump directory" in text,
               "a pending entry for no release is not reported")
        expect("pending.txt:7: `Z` is not in hosts.conf" in text,
               "a pending entry for no class is not reported")

    section = matrix_section(f"x\n{MATRIX_BEGIN}\nold\n{MATRIX_END}\ny")
    expect(section is not None, "the selector-matrix markers are not found")

    for failure in failures:
        print("FAIL: " + failure)
    print(f"compare-releases self-test: {'failed' if failures else 'passed'}")
    return 1 if failures else 0


def main():
    parser = argparse.ArgumentParser(add_help=True, description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("older", nargs="?", default="docs/headers/macos-15.6.1")
    parser.add_argument("newer", nargs="?", default="docs/headers/macos-26.6.2")
    parser.add_argument("--unresolved", action="store_true",
                        help="list selectors no dumped class on either side declares")
    parser.add_argument("--markdown", action="store_true", help="emit a Markdown table")
    parser.add_argument("--strict", action="store_true", help="exit 1 if anything diverges")
    parser.add_argument("--matrix", nargs="*", metavar="DIR",
                        help="N-way table by hosts.conf category; defaults to every "
                             "docs/headers/macos-* directory, oldest first")
    parser.add_argument("--write", action="store_true",
                        help="with --matrix: rewrite the section in " + MATRIX_DOC)
    parser.add_argument("--check", action="store_true",
                        help="with --matrix: exit 1 if the section in " + MATRIX_DOC
                             + " is stale")
    parser.add_argument("--check-dumps", action="store_true",
                        help="exit 1 if a release lacks a header hosts.conf names and "
                             + PENDING + " does not list it")
    parser.add_argument("--self-test", action="store_true",
                        help="check --check-dumps on a scratch tree")
    args = parser.parse_args()

    if args.self_test:
        return self_test()
    if args.check_dumps:
        return check_dumps()
    if args.matrix is not None and (args.write or args.check):
        if args.matrix:
            parser.error("--write and --check read every docs/headers/macos-* directory")
        return write_or_check_matrix(write=args.write)
    if args.matrix is not None:
        return run_matrix(args.matrix)

    older = args.older if os.path.isabs(args.older) else os.path.join(ROOT, args.older)
    newer = args.newer if os.path.isabs(args.newer) else os.path.join(ROOT, args.newer)
    a_label, b_label = os.path.basename(older), os.path.basename(newer)

    a_index, a_present = parse_header_dir(older)
    b_index, b_present = parse_header_dir(newer)
    a_flat, b_flat = flatten(a_index), flatten(b_index)
    class_names = set(a_index) | set(b_index)
    used, skipped_files = collect_selectors(class_names)

    buckets = collections.defaultdict(list)
    for selector in sorted(used):
        bucket, detail = classify(selector, a_flat, b_flat, a_index, b_index)
        buckets[bucket].append((selector, detail, used[selector][0]))

    print(f"{a_label}: {len(a_index)} classes, {sum(len(v) for v in a_index.values())} selectors")
    print(f"{b_label}: {len(b_index)} classes, {sum(len(v) for v in b_index.values())} selectors")
    print(f"helper dispatches {len(used)} distinct selector literals "
          f"(skipped {len(skipped_files)} non-dispatching source files)\n")

    for bucket, title in [
        ("ONLY-B", f"PRESENT ON {b_label}, ABSENT ON {a_label}  (regression risk)"),
        ("ONLY-A", f"PRESENT ON {a_label}, ABSENT ON {b_label}  (fallback needed)"),
    ]:
        rows = buckets[bucket]
        print(f"=== {title}: {len(rows)}")
        if args.markdown and rows:
            print("\n| Selector | Class | Call site |\n|---|---|---|")
            for selector, detail, site in rows:
                print(f"| `{selector}` | `{detail}` | {site} |")
            print()
        else:
            for selector, detail, site in rows:
                print(f"  {selector}\n      on {detail}\n      {site}")
        print()

    print(f"=== BOTH: {len(buckets['BOTH'])}")
    print(f"=== UNCOMPARABLE: {len(buckets['UNCOMPARABLE'])}  "
          f"(class dumped on one side only; get the other dump before reading anything into it)")
    for selector, detail, _site in buckets["UNCOMPARABLE"]:
        print(f"  {selector}: {detail}")
    print(f"\n=== UNRESOLVED: {len(buckets['UNRESOLVED'])}"
          f"{'' if args.unresolved else '  (--unresolved to list)'}")
    if args.unresolved:
        for selector, _, site in buckets["UNRESOLVED"]:
            print(f"  {selector}\n      {site}")

    diverged = len(buckets["ONLY-A"]) + len(buckets["ONLY-B"])
    if args.strict and diverged:
        print(f"\nstrict: {diverged} selector(s) diverge", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
