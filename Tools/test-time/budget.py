#!/usr/bin/env python3
"""Hold `swift test` to a time budget, and print where its time goes.

Why this exists
---------------
A full `swift test` is a fixed cost every check pays, locally and in the gate, and it only
grows: each new test is a few hundred milliseconds nobody notices, and a test that sleeps,
waits out a real timeout or scans the tree with a slow regex is tens of seconds nobody
notices either, because the run still passes. Tests are meant to keep growing, so this does
not cap how many there are. It makes the slow ones VISIBLE on every run, and fails on two
things:

  a. a single test over the per-test limit, unless `budget.json` lists it with a reason
     and a limit of its own. A listed test over its own limit fails too, and a listed test
     that no longer exists fails, so the list cannot rot into a blanket exemption. A listed
     test now far under the general limit is a WARNING naming the command that drops it.
  b. the total time spent running tests over the baseline in `budget.json` plus a margin.

A test over its limit is run once more, alone, before it fails
---------------------------------------------------------------
A per-test time is wall time inside a parallel bundle, so a test that started while the
machine was saturated is charged for the wait, and one run in many puts an ordinary test over
the limit. A check that fails on that noise is re-run by whoever reads it, which costs a full
`swift test` each time. So with `--run`, every test over its limit is run again by itself
(`swift test --skip-build --filter`, one process, only those tests), and it fails only if it
is over its limit THERE too. One that is under it alone is reported as a warning with both
times. The decision is `reconcile`, a pure function of the two runs, which the self-test
holds. A run read with `--xunit` has nothing to re-run, and is judged as it stands.

What it measures, and why those
-------------------------------
Every number comes from the JUnit files `swift test --xunit-output` writes: Swift Testing's
(`<path>-swift-testing.xml`) and XCTest's (`<path>`). Each test bundle is one `<testsuite>`,
and bundles run one after another, so

  * "test time" is the sum of the bundles' wall times: the time `swift test` spends running
    tests, without the build in front of it, which an incremental build makes anything from
    5 to 90 seconds and which is not a test's doing.
  * "per-test time" is each test's own wall time. Tests in a bundle run in parallel, so this
    includes waiting for a busy machine; a test that starts while a bundle saturates the
    cores is charged for it. That is why the limit is generous, and why the slowest list is
    the thing to read when a number moves.
  * the times do not travel from machine to machine. A baseline is therefore a measurement on
    one named machine (the `local` profile), and another machine (`ci`) scales both the
    baseline and the limits by its own factor. The test count is not stored: it is printed
    from each run, so the file holds no number that a new test makes stale.

Updating the baseline is a decision, not a fix
----------------------------------------------
`--update-baseline --reason "..."` writes the run's numbers as the new baseline and appends
the reason to the history in `budget.json`, so a reviewer sees every time the budget moved
and why. Never update it to make a failing run pass without saying what got slower; the
history is how ten seconds a month stays visible. A run that is FASTER than the baseline by
more than the margin is reported, so the baseline can come down with it.

Usage
-----
    python3 Tools/test-time/budget.py --run                 # swift test, then the budget
    python3 Tools/test-time/budget.py --run -- --skip-build # arguments after -- go to swift test
    python3 Tools/test-time/budget.py --xunit PATH          # a run someone already made
    python3 Tools/test-time/budget.py --xunit PATH --profile ci
    python3 Tools/test-time/budget.py --xunit PATH --update-baseline --reason "..."
    python3 Tools/test-time/budget.py --drop-allowlist 'Suite.*'  # remove an entry by its pattern
    python3 Tools/test-time/budget.py --self-test           # the parser and the checks

Exit status 1 when the budget fails or the tests did; 2 on a usage error.
"""

import argparse
import datetime
import fnmatch
import json
import os
import platform
import re
import subprocess
import sys
import xml.etree.ElementTree as ET

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
BUDGET = os.path.join(os.path.dirname(os.path.abspath(__file__)), "budget.json")
DEFAULT_XUNIT = os.path.join(ROOT, ".build", "test-times", "xunit.xml")


# ---------------------------------------------------------------------------------------
# Reading a run
# ---------------------------------------------------------------------------------------

class Run:
    """The bundles and tests of one `swift test`."""

    def __init__(self):
        self.bundles = []   # [(name, seconds, tests)]
        self.tests = {}     # id -> seconds (the longest, when an id repeats)
        self.failures = 0
        self.skipped = 0

    @property
    def test_seconds(self):
        return sum(seconds for _, seconds, _ in self.bundles)

    @property
    def count(self):
        return sum(tests for _, _, tests in self.bundles)


def read_xunit(text, run):
    """Add one JUnit document's bundles and tests to `run`."""
    root = ET.fromstring(text)
    suites = [root] if root.tag == "testsuite" else list(root.iter("testsuite"))
    for suite in suites:
        cases = list(suite.iter("testcase"))
        modules = {}
        for case in cases:
            module = (case.get("classname") or "?").split(".")[0]
            modules[module] = modules.get(module, 0) + 1
            test = f"{case.get('classname')}/{case.get('name')}"
            seconds = float(case.get("time") or 0)
            run.tests[test] = max(run.tests.get(test, 0.0), seconds)
            if case.find("failure") is not None or case.find("error") is not None:
                run.failures += 1
            if case.find("skipped") is not None:
                run.skipped += 1
        if not cases:
            continue
        # Swift Testing names every bundle's suite "TestResults"; the module its tests
        # belong to is the bundle.
        name = max(modules, key=modules.get)
        run.bundles.append((name, float(suite.get("time") or 0), len(cases)))


def read_run(xunit):
    """The run whose JUnit files `swift test --xunit-output XUNIT` wrote."""
    run = Run()
    base, extension = os.path.splitext(xunit)
    found = 0
    for path in (xunit, f"{base}-swift-testing{extension}"):
        if os.path.isfile(path):
            with open(path, encoding="utf-8") as handle:
                read_xunit(handle.read(), run)
            found += 1
    if not found:
        raise SystemExit(f"error: no JUnit output at {xunit} (or its -swift-testing twin); "
                         "run `swift test --xunit-output` with that path first")
    return run


# ---------------------------------------------------------------------------------------
# The budget
# ---------------------------------------------------------------------------------------

def load_budget(path=BUDGET):
    with open(path, encoding="utf-8") as handle:
        return json.load(handle)


def profile_of(budget, name):
    profiles = budget["profiles"]
    if name not in profiles:
        raise SystemExit(f"error: no profile '{name}' in budget.json "
                         f"(it has {', '.join(sorted(profiles))})")
    return profiles[name]


def baseline_for(budget, name):
    """(baseline test seconds, scale, the profile it was measured on) for profile `name`."""
    profile = profile_of(budget, name)
    scale = float(profile.get("scale", 1.0))
    if "baseline" in profile:
        return float(profile["baseline"]["test_seconds"]), 1.0, name, scale
    measured = budget["profiles"][budget["baseline_profile"]]["baseline"]
    return float(measured["test_seconds"]) * scale, scale, budget["baseline_profile"], scale


def allowance(budget, test):
    """The allowlist entry that covers `test`, or None."""
    for entry in budget.get("allowlist", []):
        if fnmatch.fnmatchcase(test, entry["test"]):
            return entry
    return None


# An allowlist entry whose slowest test is under this fraction of the general limit excuses
# nothing a noisy run would need, so it is reported as one to drop. A half, so a test that
# needs its entry on a slow day is not told to give it up on a fast one.
DROPPABLE_FRACTION = 0.5


def limit_for(budget, test, scale):
    """The limit `test` is held to: its allowlist entry's, or the general one, scaled."""
    entry = allowance(budget, test)
    base = float(entry["limit_seconds"]) if entry else float(budget["per_test_limit_seconds"])
    return base * scale


def over_limit(run, budget, profile_name):
    """The tests in `run` over the limit they are held to, slowest first."""
    _, _, _, scale = baseline_for(budget, profile_name)
    return [test for test, seconds in sorted(run.tests.items(), key=lambda item: -item[1])
            if seconds > limit_for(budget, test, scale)]


def reconcile(findings, run, rerun, budget, profile_name):
    """`findings` with each per-test failure that `rerun` cleared turned into a warning.

    `rerun` holds the over-limit tests run again by themselves. A test under its limit alone
    was charged for a busy machine in the full run; one still over it, or missing from the
    re-run, keeps its failure, with both times when there are two.
    """
    _, _, _, scale = baseline_for(budget, profile_name)
    cleared = {}
    for test in over_limit(run, budget, profile_name):
        alone = rerun.tests.get(test)
        if alone is not None and alone <= limit_for(budget, test, scale):
            cleared[test] = alone
    out = []
    for severity, message in findings:
        test = next((name for name in cleared if message.startswith(f"{name} took ")), None)
        if severity == "fail" and test is not None:
            out.append(("warn", f"{test} took {run.tests[test]:.2f}s in the full run and "
                                f"{cleared[test]:.2f}s run alone, under its limit of "
                                f"{limit_for(budget, test, scale):.2f}s: a busy machine, not a "
                                "slow test"))
        else:
            out.append((severity, message))
    # The advice to make a test faster is for a failure, and a cleared one is not.
    if not any(severity == "fail" and "over the per-test limit" in message
               for severity, message in out):
        out = [(severity, message) for severity, message in out
               if not message.startswith("a test over the limit:")]
    return out


def rerun_alone(tests, xunit, swift_test_args):
    """Runs `tests` again in one `swift test --skip-build`, and reads what it measured."""
    base, extension = os.path.splitext(xunit)
    path = f"{base}-rerun{extension}"
    for stale in (path, f"{base}-rerun-swift-testing{extension}"):
        if os.path.exists(stale):
            os.remove(stale)
    pattern = "|".join(re.escape(test) for test in tests)
    arguments = [argument for argument in swift_test_args if argument != "--skip-build"]
    command = ["swift", "test", "--skip-build", "--filter", pattern, "--xunit-output", path]
    command += arguments
    print(f"==> re-running {len(tests)} test(s) over the limit, alone: " + " ".join(command),
          flush=True)
    subprocess.run(command, cwd=ROOT, check=False, stdout=subprocess.DEVNULL)
    try:
        return read_run(path)
    except SystemExit:
        return Run()


def drop_allowlist(budget, pattern, path=BUDGET):
    """Removes the allowlist entry whose pattern is `pattern`, and writes the file."""
    entries = budget.get("allowlist", [])
    kept = [entry for entry in entries if entry["test"] != pattern]
    if len(kept) == len(entries):
        raise SystemExit(f"error: no allowlist entry is '{pattern}' "
                         f"(the entries are {', '.join(repr(e['test']) for e in entries)})")
    budget["allowlist"] = kept
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(budget, handle, indent=2)
        handle.write("\n")


def check(run, budget, profile_name):
    """[(severity, message)] for this run against the budget. Severity is fail, warn or info."""
    if not run.tests:
        # An empty run is under every limit; it is never a pass.
        return [("fail", "the JUnit files hold no test cases, so nothing was measured; did "
                         "`swift test --xunit-output` run, with that path?")]
    findings = []
    _, _, _, scale = baseline_for(budget, profile_name)
    limit = float(budget["per_test_limit_seconds"]) * scale

    # a. Each test.
    for test, seconds in sorted(run.tests.items(), key=lambda item: -item[1]):
        entry = allowance(budget, test)
        if entry is None:
            if seconds > limit:
                findings.append(("fail", f"{test} took {seconds:.2f}s, over the per-test limit "
                                         f"of {limit:.2f}s"))
        elif seconds > float(entry["limit_seconds"]) * scale:
            findings.append(("fail", f"{test} took {seconds:.2f}s, over the "
                                     f"{float(entry['limit_seconds']) * scale:.2f}s its "
                                     f"allowlist entry grants ({entry['reason']})"))
    for entry in budget.get("allowlist", []):
        matched = [seconds for test, seconds in run.tests.items()
                   if fnmatch.fnmatchcase(test, entry["test"])]
        if not matched:
            findings.append(("fail", f"the allowlist entry '{entry['test']}' matches no test "
                                     "in this run; remove it"))
        elif max(matched) <= limit * DROPPABLE_FRACTION:
            findings.append(("warn", f"the allowlist entry '{entry['test']}' is not needed: its "
                                     f"slowest test took {max(matched):.2f}s, well under the "
                                     f"general limit of {limit:.2f}s. Drop it: "
                                     f"python3 Tools/test-time/budget.py --drop-allowlist "
                                     f"'{entry['test']}'"))

    if any("over the per-test limit" in message for _, message in findings):
        findings.append(("info", "a test over the limit: make it faster (a test clock instead "
                                 "of a sleep, a fake instead of a real listener or process, a "
                                 "substring test before a regex), or list it in "
                                 "Tools/test-time/budget.json with the reason it must take "
                                 "that long"))

    # b. The total.
    baseline, _, measured_on, _ = baseline_for(budget, profile_name)
    margin = budget["margin"]
    allowed = baseline + max(baseline * float(margin["fraction"]),
                             float(margin["minimum_seconds"]) * scale)
    total = run.test_seconds
    ratio = f"{total / baseline:.2f}x the baseline" if baseline else "no baseline"
    # A profile whose baseline is only a scaled estimate may report the total without failing
    # on it (`enforce_total: false`), until a run on that machine is recorded as its own.
    enforced = profile_of(budget, profile_name).get("enforce_total", True)
    if total > allowed:
        findings.append(("fail" if enforced else "warn",
                         f"tests ran for {total:.1f}s, over the budget of {allowed:.1f}s "
                                 f"(baseline {baseline:.1f}s from the '{measured_on}' profile, "
                                 f"plus the margin). Read the slowest list above for what grew; "
                                 "if the growth is wanted, update the baseline with "
                                 "--update-baseline --reason, which records why"))
    elif total < baseline - (allowed - baseline):
        findings.append(("info", f"tests ran for {total:.1f}s, well under the baseline "
                                 f"{baseline:.1f}s: lower it with --update-baseline --reason"))
    findings.append(("info", f"{total:.1f}s of tests against a budget of {allowed:.1f}s "
                             f"({ratio}, profile '{profile_name}')"))
    return findings


def update_baseline(run, budget, profile_name, reason, path=BUDGET):
    profile = profile_of(budget, profile_name)
    today = datetime.date.today().isoformat()
    # The machine is this one only for the profile measured here. Another profile's run is
    # read from its JUnit files (the gate uploads them), so it names the profile instead.
    machine = (machine_description() if profile_name == budget["baseline_profile"]
               else f"a run on the '{profile_name}' machine")
    # No test or bundle count: every new test would make it stale, and nothing reads it.
    profile["baseline"] = {
        "test_seconds": round(run.test_seconds, 1),
        "measured": today,
        "machine": machine,
    }
    # A profile with a measured baseline of its own is held to it.
    profile.pop("enforce_total", None)
    budget.setdefault("history", []).append(
        {"date": today, "profile": profile_name, "test_seconds": round(run.test_seconds, 1),
         "reason": reason})
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(budget, handle, indent=2)
        handle.write("\n")


def machine_description():
    """The machine a baseline was measured on, as `sysctl` names it, without anything personal."""
    try:
        chip = subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True,
                              text=True, check=False, timeout=5).stdout.strip()
        cores = subprocess.run(["sysctl", "-n", "hw.ncpu"], capture_output=True, text=True,
                               check=False, timeout=5).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        chip, cores = "", ""
    return f"{chip or platform.machine()}, {cores or '?'} cores, macOS {platform.mac_ver()[0]}"


# ---------------------------------------------------------------------------------------
# Printing
# ---------------------------------------------------------------------------------------

def report(run, findings, slowest):
    print(f"\n== Test time: {run.count} tests in {len(run.bundles)} bundles, "
          f"{run.test_seconds:.1f}s running ({run.failures} failed, {run.skipped} skipped)")
    print(f"\nSlowest {slowest} tests (wall time, parallel within a bundle):")
    for test, seconds in sorted(run.tests.items(), key=lambda item: -item[1])[:slowest]:
        print(f"  {seconds:7.2f}s  {test}")
    print("\nSlowest 5 bundles:")
    for name, seconds, tests in sorted(run.bundles, key=lambda item: -item[1])[:5]:
        print(f"  {seconds:7.2f}s  {name} ({tests} tests)")
    print()
    annotate = os.environ.get("GITHUB_ACTIONS") == "true"
    for severity, message in findings:
        print(f"  {severity.upper():5} {message}")
        if annotate and severity in ("fail", "warn"):
            kind = "error" if severity == "fail" else "warning"
            print(f"::{kind} title=Test time budget::{message}")


# ---------------------------------------------------------------------------------------
# Self-test
# ---------------------------------------------------------------------------------------

SAMPLE = """<?xml version="1.0" encoding="UTF-8"?>
<testsuites>
  <testsuite name="TestResults" tests="3" time="4.0">
    <testcase classname="ATests.Fast" name="one()" time="0.1"/>
    <testcase classname="ATests.Slow" name="sleeps()" time="3.5"/>
    <testcase classname="ATests.Slow" name="listed()" time="2.5"><skipped/></testcase>
  </testsuite>
  <testsuite name="TestResults" tests="1" time="1.0">
    <testcase classname="BTests.Fails" name="no()" time="0.2"><failure message="x"/></testcase>
  </testsuite>
</testsuites>
"""


NOISY = """<testsuites><testsuite name="TestResults" tests="3" time="9.0">
  <testcase classname="CTests.Slow" name="really()" time="4.5"/>
  <testcase classname="CTests.Busy" name="charged()" time="2.5"/>
  <testcase classname="CTests.Fast" name="quick()" time="0.1"/>
</testsuite></testsuites>"""
ALONE = """<testsuites><testsuite name="TestResults" tests="2" time="5.0">
  <testcase classname="CTests.Slow" name="really()" time="4.1"/>
  <testcase classname="CTests.Busy" name="charged()" time="0.3"/>
</testsuite></testsuites>"""


def self_test():
    failures = []

    def expect(condition, message):
        if not condition:
            failures.append(message)

    run = Run()
    read_xunit(SAMPLE, run)
    expect([name for name, _, _ in run.bundles] == ["ATests", "BTests"],
           f"bundles read as {run.bundles}")
    expect(abs(run.test_seconds - 5.0) < 1e-9, f"test seconds read as {run.test_seconds}")
    expect(run.count == 4 and run.failures == 1 and run.skipped == 1,
           f"counts read as {run.count}, {run.failures} failed, {run.skipped} skipped")

    budget = {
        "per_test_limit_seconds": 2.0,
        "margin": {"fraction": 0.1, "minimum_seconds": 1.0},
        "baseline_profile": "local",
        "profiles": {"local": {"scale": 1.0, "baseline": {"test_seconds": 5.0}},
                     "ci": {"scale": 2.0}},
        "allowlist": [{"test": "ATests.Slow/listed()", "limit_seconds": 3.0, "reason": "r"},
                      {"test": "Gone.*", "limit_seconds": 1.0, "reason": "r"}],
    }
    fails = [message for severity, message in check(run, budget, "local") if severity == "fail"]
    expect(any("sleeps()" in message for message in fails), "an unlisted slow test passed")
    expect(not any("listed()" in message for message in fails), "a listed test failed")
    expect(any("'Gone.*'" in message for message in fails), "a stale entry passed")
    expect(not any("over the budget" in message for message in fails), "an on-budget run failed")

    run.bundles.append(("CTests", 2.0, 1))
    fails = [message for severity, message in check(run, budget, "local") if severity == "fail"]
    expect(any("over the budget" in message for message in fails), "an over-budget run passed")
    # On a machine twice as slow, the same run is inside both its limits and its budget.
    fails = [message for severity, message in check(run, budget, "ci") if severity == "fail"]
    expect(not any("sleeps()" in message or "over the budget" in message for message in fails),
           f"the ci scale was not applied: {fails}")

    findings = check(Run(), budget, "local")
    expect([severity for severity, _ in findings] == ["fail"], "an empty run passed")

    # A test over the limit in the full run and under it alone is a warning, not a failure;
    # one still over it alone, or not re-run at all, keeps its failure.
    noisy = Run()
    read_xunit(NOISY, noisy)
    findings = check(noisy, budget, "local")
    expect(over_limit(noisy, budget, "local") == ["CTests.Slow/really()", "CTests.Busy/charged()"],
           f"over the limit read as {over_limit(noisy, budget, 'local')}")
    alone = Run()
    read_xunit(ALONE, alone)
    reconciled = reconcile(findings, noisy, alone, budget, "local")
    fails = [message for severity, message in reconciled if severity == "fail"]
    warns = [message for severity, message in reconciled if severity == "warn"]
    expect(any("really()" in message for message in fails), f"a slow test was cleared: {fails}")
    expect(not any("charged()" in message for message in fails),
           f"a test under its limit alone still failed: {fails}")
    expect(any("charged()" in message and "run alone" in message for message in warns),
           f"the cleared test was not reported: {warns}")
    reconciled = reconcile(findings, noisy, Run(), budget, "local")
    expect(sum("over the per-test limit" in message for severity, message in reconciled
               if severity == "fail") == 2, "a test missing from the re-run was cleared")

    # An entry far under the general limit is a warning that names the command to drop it.
    fast = Run()
    read_xunit(SAMPLE.replace('time="2.5"', 'time="0.4"'), fast)
    warns = [message for severity, message in check(fast, budget, "local") if severity == "warn"]
    expect(any("'ATests.Slow/listed()'" in message and "--drop-allowlist" in message
               for message in warns), f"a droppable entry was not reported: {warns}")
    expect(not any("Drop it" in message for severity, message in check(run, budget, "local")),
           "an entry still needed was reported as droppable")

    for failure in failures:
        print(f"FAIL  {failure}")
    print(f"self-test: {'ok' if not failures else f'{len(failures)} failure(s)'}")
    return 1 if failures else 0


# ---------------------------------------------------------------------------------------

def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--run", action="store_true",
                        help="run `swift test` first, with any arguments after --")
    parser.add_argument("--xunit", default=DEFAULT_XUNIT,
                        help="the path given to `swift test --xunit-output`")
    parser.add_argument("--profile", default="local", help="which budget.json profile applies")
    parser.add_argument("--slowest", type=int, default=10, help="how many tests to list")
    parser.add_argument("--update-baseline", action="store_true")
    parser.add_argument("--reason", help="why the baseline moved; required to update it")
    parser.add_argument("--drop-allowlist", metavar="PATTERN",
                        help="remove the allowlist entry with this pattern from budget.json")
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("swift_test_args", nargs="*", help=argparse.SUPPRESS)
    args = parser.parse_args()

    if args.self_test:
        return self_test()
    if args.drop_allowlist:
        drop_allowlist(load_budget(), args.drop_allowlist)
        print(f"Removed '{args.drop_allowlist}' from Tools/test-time/budget.json; commit it.")
        return 0
    if args.update_baseline and not args.reason:
        parser.error("--update-baseline needs --reason: the history is how the budget's moves "
                     "stay visible")

    tests_status = 0
    if args.run:
        os.makedirs(os.path.dirname(args.xunit), exist_ok=True)
        base, extension = os.path.splitext(args.xunit)
        for stale in (args.xunit, f"{base}-swift-testing{extension}"):
            if os.path.exists(stale):
                os.remove(stale)
        command = ["swift", "test", "--xunit-output", args.xunit] + args.swift_test_args
        print("==> " + " ".join(command), flush=True)
        tests_status = subprocess.run(command, cwd=ROOT, check=False).returncode

    run = read_run(args.xunit)
    budget = load_budget()
    findings = check(run, budget, args.profile)
    slow = over_limit(run, budget, args.profile)
    if args.run and slow and not tests_status:
        findings = reconcile(findings, run, rerun_alone(slow, args.xunit, args.swift_test_args),
                             budget, args.profile)
    report(run, findings, args.slowest)
    failed = any(severity == "fail" for severity, _ in findings)

    if args.update_baseline:
        if tests_status or run.failures:
            raise SystemExit("error: the tests failed; a failing run is not a baseline")
        update_baseline(run, budget, args.profile, args.reason)
        print(f"\nBaseline for '{args.profile}' is now {run.test_seconds:.1f}s "
              f"({run.count} tests); commit Tools/test-time/budget.json with the change it "
              "describes.")
        return 0
    if tests_status:
        print(f"\nswift test exited {tests_status}; that is the failure to read first.")
    return 1 if failed or tests_status else 0


if __name__ == "__main__":
    sys.exit(main())
