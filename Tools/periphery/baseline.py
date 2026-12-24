#!/usr/bin/env python3
"""Hold Periphery's findings to the committed baseline, exactly, with a reason for each.

The rule
--------
`Tools/periphery/baseline.json` lists every declaration Periphery reports as unused that is
kept anyway, each with one sentence saying why. A scan passes only when the findings and the
baseline are the SAME set:

  a. a finding the baseline does not list fails: remove the code, or list it with a reason;
  b. an entry no finding matches fails: the code was deleted or is now used, so the entry is
     an exception nobody needs, and leaving it would let the same declaration go unused again
     without anyone noticing;
  c. an entry with an empty reason fails, and so does an entry filed under a file the
     declaration is no longer in.

Periphery's own `--baseline` does only (a): a stale entry is ignored, and its writer accepts
every current finding at once, so the list could only grow. This is the replacement for both.

How entries are matched
-----------------------
By USR, the compiler's identifier for a declaration, which survives an edit that moves it to
another line and changes when its name, its signature or (for a private declaration) its
file changes. Each entry also carries the file and the declaration's kind and name, which is
what a person reads; only the USR is compared.

Commands
--------
    python3 Tools/periphery/baseline.py FINDINGS.json            # compare; exit 1 on any of a-c
    python3 Tools/periphery/baseline.py FINDINGS.json --record   # make the file match the scan
    python3 Tools/periphery/baseline.py --check                  # the file alone: shape, reasons
    python3 Tools/periphery/baseline.py --self-test

`--record` drops the entries no finding matches and adds every new finding with an EMPTY
reason, which fails (c) until a person writes one. It cannot accept a finding by itself.
FINDINGS.json is `periphery scan --format json`; `Tools/periphery/scan.sh` produces it and
runs this, so a person normally runs that instead.
"""

import argparse
import json
import os
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
BASELINE = os.path.join(ROOT, "Tools", "periphery", "baseline.json")
FIELDS = {"declaration", "reason", "usr"}


def findings_from(document):
    """{usr: (file, declaration, line)} from Periphery's JSON output."""
    found = {}
    for result in document:
        path, line = result["location"].split(":")[:2]
        declaration = f"{result['kind']} {result['name']}"
        for usr in result["ids"]:
            found[usr] = (path, declaration, int(line))
    return found


def entries_from(baseline):
    """{usr: (file, declaration, reason)} from the baseline document."""
    entries = {}
    for path, listed in baseline.items():
        for entry in listed:
            entries[entry.get("usr", "")] = (path, entry.get("declaration", ""),
                                             entry.get("reason", ""))
    return entries


def shape_problems(baseline):
    """What is wrong with the file on its own: fields, duplicates, empty reasons."""
    problems = []
    if not isinstance(baseline, dict):
        return ["the baseline is not an object keyed by file"]
    seen = set()
    for path, listed in baseline.items():
        if not isinstance(listed, list):
            problems.append(f"{path}: not a list of entries")
            continue
        for entry in listed:
            if not isinstance(entry, dict) or set(entry) != FIELDS:
                problems.append(f"{path}: an entry must have exactly {sorted(FIELDS)}: {entry}")
                continue
            if entry["usr"] in seen:
                problems.append(f"{path}: {entry['declaration']} is listed twice")
            seen.add(entry["usr"])
            if not entry["reason"].strip():
                problems.append(f"{path}: {entry['declaration']} has no reason. Say in one "
                                "sentence why it stays, or remove the code")
    return problems


def compare(found, baseline):
    """Every way the findings and the baseline differ, as lines a person can act on."""
    problems = shape_problems(baseline)
    entries = entries_from(baseline)
    for usr in sorted(set(found) - set(entries), key=lambda usr: found[usr]):
        path, declaration, line = found[usr]
        problems.append(f"{path}:{line}: {declaration} is unused and not in the baseline. "
                        "Remove it, or run scan.sh --record and write its reason")
    for usr in sorted(set(entries) - set(found), key=lambda usr: entries[usr][:2]):
        path, declaration, _ = entries[usr]
        problems.append(f"{path}: {declaration} is in the baseline and no longer reported "
                        "(deleted, renamed or now used). Run scan.sh --record to drop it")
    for usr in sorted(set(entries) & set(found), key=lambda usr: found[usr]):
        if entries[usr][0] != found[usr][0]:
            problems.append(f"{found[usr][0]}: {found[usr][1]} is filed under "
                            f"{entries[usr][0]}. Run scan.sh --record to move it")
    return problems


def record(found, baseline):
    """The baseline made to match the findings: stale entries dropped, moved ones refiled,
    new ones added with an empty reason. Reasons already written are kept."""
    reasons = {usr: reason for usr, (_, _, reason) in entries_from(baseline).items()}
    recorded = {}
    for usr, (path, declaration, _) in found.items():
        recorded.setdefault(path, []).append(
            {"declaration": declaration, "reason": reasons.get(usr, ""), "usr": usr})
    return {path: sorted(listed, key=lambda entry: (entry["declaration"], entry["usr"]))
            for path, listed in sorted(recorded.items())}


def write(baseline, path=BASELINE):
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(json.dumps(baseline, indent=1, ensure_ascii=False, sort_keys=True) + "\n")


def load(path):
    with open(path, encoding="utf-8") as handle:
        return json.load(handle)


# ---------------------------------------------------------------------------------------

def self_test():
    failures = []

    def expect(condition, message):
        if not condition:
            failures.append(message)

    findings = [
        {"ids": ["s:A"], "kind": "var.instance", "name": "kept",
         "location": "Sources/A.swift:3:7"},
        {"ids": ["s:B"], "kind": "function.method.instance", "name": "fresh()",
         "location": "Sources/B.swift:9:8"},
    ]
    found = findings_from(findings)
    expect(found["s:B"] == ("Sources/B.swift", "function.method.instance fresh()", 9),
           f"a finding read as {found['s:B']}")

    baseline = {
        "Sources/A.swift": [{"declaration": "var.instance kept", "reason": "held alive",
                             "usr": "s:A"}],
        "Sources/C.swift": [{"declaration": "var.static gone", "reason": "r", "usr": "s:C"}],
    }
    problems = compare(found, baseline)
    expect(any("fresh()" in problem and "not in the baseline" in problem
               for problem in problems), f"a new finding passed: {problems}")
    expect(any("gone" in problem and "no longer reported" in problem for problem in problems),
           f"a stale entry passed: {problems}")
    expect(not any("kept" in problem for problem in problems), "a listed finding failed")

    recorded = record(found, baseline)
    expect("Sources/C.swift" not in recorded, "recording kept a stale entry")
    expect(recorded["Sources/A.swift"][0]["reason"] == "held alive", "recording lost a reason")
    expect(recorded["Sources/B.swift"][0]["reason"] == "", "recording invented a reason")
    problems = compare(found, recorded)
    expect(len(problems) == 1 and "has no reason" in problems[0],
           f"a recorded finding without a reason passed, or more failed: {problems}")

    recorded["Sources/B.swift"][0]["reason"] = "a protocol requires it"
    expect(compare(found, recorded) == [], f"a matching baseline failed: {compare(found, recorded)}")

    moved = {"Sources/Old.swift": recorded["Sources/A.swift"],
             "Sources/B.swift": recorded["Sources/B.swift"]}
    expect(any("filed under Sources/Old.swift" in problem for problem in compare(found, moved)),
           "an entry under the wrong file passed")

    expect(any("exactly" in problem for problem in shape_problems(
        {"Sources/A.swift": [{"usr": "s:A", "reason": "r"}]})), "an entry missing a field passed")
    duplicate = {"Sources/A.swift": baseline["Sources/A.swift"] * 2}
    expect(any("listed twice" in problem for problem in shape_problems(duplicate)),
           "a duplicate entry passed")

    with tempfile.TemporaryDirectory() as directory:
        path = os.path.join(directory, "baseline.json")
        write(recorded, path)
        expect(load(path) == recorded, "the file did not round-trip")

    for failure in failures:
        print(f"FAIL  {failure}")
    print(f"self-test: {'ok' if not failures else f'{len(failures)} failure(s)'}")
    return 1 if failures else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("findings", nargs="?", help="`periphery scan --format json` output")
    parser.add_argument("--record", action="store_true",
                        help="make the baseline match the findings; new entries get no reason")
    parser.add_argument("--check", action="store_true",
                        help="check the committed baseline's shape and reasons only")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()

    if args.self_test:
        return self_test()
    baseline = load(BASELINE)
    if args.check:
        problems = shape_problems(baseline)
    elif not args.findings:
        parser.error("give the findings file, or --check, or --self-test")
    else:
        found = findings_from(load(args.findings))
        if args.record:
            write(record(found, baseline))
            problems = shape_problems(load(BASELINE))
            print(f"==> Wrote Tools/periphery/baseline.json: {len(found)} entries. "
                  "Review its diff before committing it.")
        else:
            problems = compare(found, baseline)

    for problem in problems:
        print(problem)
    if problems:
        print(f"==> {len(problems)} problem(s) with Tools/periphery/baseline.json.")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
