#!/usr/bin/env python3
"""Hold the Swift workflows to the repository's CI policy.

    python3 Tools/ci/workflow-policy.py               # check .github/, print one line per problem
    python3 Tools/ci/workflow-policy.py --root DIR    # check another tree (the self-test does)
    python3 Tools/ci/workflow-policy.py --self-test   # break copies of the workflows, one rule each

What it reads: every `.github/workflows/*.yml` and every `.github/actions/*/action.yml`.

What it refuses, each a rule below with its fix:

  pin          a `uses:` that is not a full 40-character commit SHA with its version in a
               trailing comment (`@<sha> # v7.0.1`). A tag can be moved to other code; a SHA
               cannot.
  allowlist    an action outside ALLOWED_ACTIONS. Each one is code that runs with the job's
               token and the checkout.
  local        a local `uses: ./…` that names nothing in the tree.
  permissions  a workflow with no top-level `permissions:`, a top-level grant of `write`,
               a job-level `write` outside the release and CLA workflows, or a scope in
               `cla.yml` outside `{contents, pull-requests, statuses}` (e.g. `actions: write`).
  trigger      a `schedule`, a `push` (the release's `push: tags:` is the one exception),
               `workflow_run`, or `pull_request_target` outside `cla.yml` (and `closed` inside
               `cla.yml`'s `pull_request_target.types`).
  checkout     an `actions/checkout` without `persist-credentials: false`, or an
               `actions/checkout` in `cla.yml` that specifies `ref:` (which could check out
               untrusted fork PR code under `pull_request_target`).
  secret       `secrets.` or `secrets: inherit` outside the release workflow (`cla.yml` may
               pass only `secrets.GITHUB_TOKEN`, never a stored secret).
  environment  a job that reads a secret (other than the run's own `GITHUB_TOKEN`) and names
               no `environment:`. A repository secret is readable by any workflow file on any
               pushed branch; an environment's are released only by the environment's rules.
  build-secret a job that holds a stored secret, names an `environment:`, or grants `write`
               permissions and also runs a build (`swift build`, `swift run`, `swift test`,
               `swift package`, `build-app.sh`, `dmg-background.swift`) in ANY step — before,
               during or after a secret. Step-level `env:` scoping inside one VM is not an
               isolation boundary; build in a separate secret-free, read-only job instead.
  injection    `${{ github.event.* }}`, `${{ github.head_ref }}`, `${{ inputs.* }}`,
               `${{ needs.*.outputs.* }}` or `${{ steps.*.outputs.* }}` inside a `run:`
               script. Pass them through `env:`.
  xcode        an Xcode path anywhere but `.github/actions/select-xcode/action.yml`, the one
               place each image's Xcode is declared, or a use of that action whose `image:`
               is not the job's own `runs-on`.

It is deterministic and needs nothing outside the standard library: the workflows are read by
the small block-YAML reader below, which covers what a workflow uses (mappings, sequences,
plain and quoted scalars, `|` and `>` blocks, one-line `[…]` and `{}` flows) and refuses
anything else by name rather than guessing.
"""

import argparse
import glob
import os
import re
import shutil
import sys
import tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))

RELEASE_WORKFLOW = ".github/workflows/swift-release.yml"
CLA_WORKFLOW = ".github/workflows/cla.yml"
CLA_ALLOWED_WRITE_SCOPES = frozenset({"contents", "pull-requests", "statuses"})

# The one place an Xcode path is spelled, and how a workflow reaches it.
XCODE_ACTION = ".github/actions/select-xcode/action.yml"
XCODE_USES = "./.github/actions/select-xcode"

# Every action a Swift workflow may use, and why it is trusted. GitHub's own, and nothing else:
# a third-party action runs with the job's token and the checkout, and pinning it by SHA
# freezes its code without making anyone read it.
ALLOWED_ACTIONS = {
    "actions/checkout": "GitHub's; every job needs the tree",
    "actions/cache": "GitHub's; the SwiftPM clone cache, never in a release",
    "actions/upload-artifact": "GitHub's; the compatibility kit and the test times",
    "actions/download-artifact": "GitHub's; the compatibility kit",
    "actions/attest-build-provenance": "GitHub's; SLSA build provenance attestation for the shipped DMG",
}

FIXES = {
    "pin": "pin it as `owner/repo@<40-hex SHA> # vX.Y.Z`, resolving the tag with "
           "`gh api repos/OWNER/REPO/commits/vX.Y.Z --jq .sha`",
    "allowlist": "use an `actions/*` action, or a `run:` step; adding to ALLOWED_ACTIONS in "
                 "Tools/ci/workflow-policy.py needs the reason it is trusted",
    "local": "point it at a workflow under .github/workflows or an action directory under "
             ".github/actions that exists",
    "permissions": "declare read-only or `{}` top-level `permissions:`, and grant `write` only "
                   "on the release signing job or `cla.yml`'s `{contents, pull-requests, statuses}`",
    "trigger": "Swift CI runs on pull_request, merge_group, workflow_dispatch, workflow_call, "
               "and the release's `push: tags:`; `cla.yml` runs on `pull_request_target` "
               "(without `closed`) and `issue_comment` only",
    "checkout": "add `persist-credentials: false` under the checkout's `with:`, and never pass "
                "`ref:` to `actions/checkout` inside `cla.yml`",
    "secret": "move the step into the release workflow's `release` job, or drop the secret",
    "environment": "add `environment: release` to the job, and store the secret on that "
                   "environment (with a required reviewer) rather than on the repository",
    "build-secret": "move the build into a separate secret-free, read-only job and pass its "
                    "outputs as an artifact; a job that holds secrets, names an environment, "
                    "or holds write permissions must never run a build step",
    "injection": "pass the value through the step's `env:` and read it as \"$NAME\"",
    "xcode": "select Xcode with `uses: ./.github/actions/select-xcode` and `with: image:` set "
             "to the job's `runs-on`; a version changes in that action only",
}


# --------------------------------------------------------------------------- the YAML reader

class YAMLError(Exception):
    pass


class Map(dict):
    """A mapping, with the line each key was on."""
    def __init__(self):
        super().__init__()
        self.lines = {}


class Seq(list):
    """A sequence, with the line each item was on."""
    def __init__(self):
        super().__init__()
        self.lines = []


class Block(str):
    """A `|` or `>` block scalar, with the line its first content line is on."""
    def __new__(cls, text, first_line):
        value = super().__new__(cls, text)
        value.first_line = first_line
        return value


def strip_comment(text):
    """`text` without a trailing ` # comment`, respecting quotes."""
    quote = None
    for index, character in enumerate(text):
        if quote:
            if character == quote:
                quote = None
        elif character in "'\"":
            quote = character
        elif character == "#" and (index == 0 or text[index - 1] in " \t"):
            return text[:index].rstrip()
    return text.rstrip()


def unquote(text):
    text = text.strip()
    if len(text) >= 2 and text[0] == text[-1] and text[0] in "'\"":
        return text[1:-1]
    return text


def split_flow(text):
    """The items of a one-line `[a, 'b, c']`, respecting quotes."""
    items, current, quote, depth = [], "", None, 0
    for character in text:
        if quote:
            current += character
            if character == quote:
                quote = None
        elif character in "'\"":
            quote = character
            current += character
        elif character in "[{":
            depth += 1
            current += character
        elif character in "]}":
            depth -= 1
            current += character
        elif character == "," and depth == 0:
            items.append(current)
            current = ""
        else:
            current += character
    if current.strip():
        items.append(current)
    return [unquote(item) for item in items]


def flow(text, number):
    text = text.strip()
    if text == "{}":
        return Map()
    if text.startswith("[") and text.endswith("]"):
        seq = Seq()
        for item in split_flow(text[1:-1]):
            seq.append(item)
            seq.lines.append(number)
        return seq
    raise YAMLError(f"line {number}: a flow collection this reader does not handle: {text}")


def key_and_rest(text, number):
    """`key: rest` -> (key, rest). A colon inside quotes or `${{ }}` is not the separator."""
    quote, depth = None, 0
    for index, character in enumerate(text):
        if quote:
            if character == quote:
                quote = None
        elif character in "'\"":
            quote = character
        elif character == "{":
            depth += 1
        elif character == "}":
            depth -= 1
        elif character == ":" and depth == 0 and (index + 1 == len(text) or text[index + 1] == " "):
            return unquote(text[:index]), text[index + 1:].strip()
    raise YAMLError(f"line {number}: expected `key: value`, found: {text}")


class Reader:
    def __init__(self, text):
        self.raw = text.split("\n")
        self.comment_lines = set()
        self.index = 0

    def peek(self):
        """(indent, text, number) of the next line with content, skipping comment lines."""
        while self.index < len(self.raw):
            line = self.raw[self.index]
            stripped = line.strip()
            if stripped.startswith("#"):
                self.comment_lines.add(self.index + 1)
            if not stripped or stripped.startswith("#"):
                self.index += 1
                continue
            if "\t" in line[:len(line) - len(line.lstrip())]:
                raise YAMLError(f"line {self.index + 1}: a tab in the indentation")
            return len(line) - len(line.lstrip(" ")), strip_comment(line.strip()), self.index + 1
        return None

    def document(self):
        first = self.peek()
        if first is None:
            return Map()
        value = self.block(first[0])
        if self.peek() is not None:
            raise YAMLError(f"line {self.peek()[2]}: content after the document ends")
        return value

    def block(self, indent):
        head = self.peek()
        if head[1].startswith("- ") or head[1] == "-":
            return self.sequence(indent)
        return self.mapping(indent)

    def mapping(self, indent, first=None):
        result = Map()
        while True:
            if first is not None:
                line_indent, text, number = first
                first = None
            else:
                head = self.peek()
                if head is None or head[0] < indent:
                    return result
                line_indent, text, number = head
                if line_indent > indent:
                    raise YAMLError(f"line {number}: indented further than its mapping")
                if text.startswith("- "):
                    return result
                self.index += 1
            key, rest = key_and_rest(text, number)
            result.lines[key] = number
            result[key] = self.value(indent, rest, number)

    def sequence(self, indent):
        result = Seq()
        while True:
            head = self.peek()
            if head is None or head[0] < indent:
                return result
            line_indent, text, number = head
            if line_indent != indent or not (text.startswith("- ") or text == "-"):
                return result
            self.index += 1
            rest = text[1:].strip()
            result.lines.append(number)
            if not rest:
                child = self.peek()
                result.append(self.block(child[0]) if child and child[0] > indent else None)
            elif not rest.startswith(("'", '"', "[", "{")) and re.match(r"^[^\s:]+:( |$)", rest):
                result.append(self.mapping(indent + 2, first=(indent + 2, rest, number)))
            else:
                result.append(self.value(indent, rest, number))

    def value(self, indent, rest, number):
        if rest in ("|", "|-", "|+", ">", ">-", ">+"):
            return self.block_scalar(indent, rest[0] == ">")
        if rest.startswith(("[", "{")):
            return flow(rest, number)
        if rest == "":
            child = self.peek()
            if child is None:
                return None
            if child[0] > indent:
                return self.block(child[0])
            if child[0] == indent and child[1].startswith("- "):
                return self.sequence(indent)
            return None
        text = unquote(rest)
        # A plain scalar continued on more-indented lines.
        while True:
            child = self.peek()
            if child is None or child[0] <= indent:
                return text
            self.index += 1
            text += " " + child[1]

    def block_scalar(self, indent, folded):
        lines, first_line = [], self.index + 1
        content_indent = None
        while self.index < len(self.raw):
            line = self.raw[self.index]
            if line.strip():
                line_indent = len(line) - len(line.lstrip(" "))
                if line_indent <= indent:
                    break
                if content_indent is None:
                    content_indent = line_indent
                    first_line = self.index + 1
                lines.append(line[content_indent:] if line_indent >= content_indent
                             else line.lstrip())
            else:
                lines.append("")
            self.index += 1
        while lines and not lines[-1]:
            lines.pop()
        return Block((" " if folded else "\n").join(lines), first_line)


def parse(text):
    reader = Reader(text)
    return reader.document(), reader.comment_lines


# --------------------------------------------------------------------------- the rules

PINNED = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(/[^@\s]+)?@[0-9a-f]{40}$")
VERSION_COMMENT = re.compile(r"#\s*v\d+(\.\d+)*\s*$")
EXPRESSION = re.compile(r"\$\{\{(.*?)\}\}", re.S)
UNTRUSTED = re.compile(
    r"\bgithub\.event\.|\bgithub\.head_ref\b|\binputs\.|\bneeds\.[^.\s]+\.outputs\.|\bsteps\.[^.\s]+\.outputs\."
)
SECRET = re.compile(r"\bsecrets\.")
# The run's own token: minted per run and scoped by `permissions:`, not a stored secret.
STORED_SECRET = re.compile(r"\bsecrets\.(?!GITHUB_TOKEN\b)")
BUILDS = re.compile(
    r"\bswift\s+(build|run|test|package)\b|\bbuild-app\.sh\b|\bdmg-background\.swift\b"
)
XCODE_PATH = re.compile(r"\bXcode[_-]\d+(?:\.\d+)*(?:\.app)?")


def paired(items, lines):
    """`zip`, refusing two lists of different lengths.

    `zip(..., strict=True)` says the same, and needs Python 3.10; the stock `/usr/bin/python3`
    a Mac's developer tools install is 3.9, which is the floor every script here runs on.
    """
    items, lines = list(items), list(lines)
    if len(items) != len(lines):
        raise ValueError(f"{len(items)} entries against {len(lines)} line numbers")
    return zip(items, lines)  # noqa: B905 (lengths checked above)


def walk_steps(document):
    """Every step of every job (or of a composite action), with where it is."""
    jobs = document.get("jobs") if isinstance(document, Map) else None
    if isinstance(jobs, Map):
        for name, job in jobs.items():
            steps = job.get("steps") if isinstance(job, Map) else None
            if isinstance(steps, Seq):
                for step, number in paired(steps, steps.lines):
                    if isinstance(step, Map):
                        yield name, step, number
    runs = document.get("runs") if isinstance(document, Map) else None
    if isinstance(runs, Map) and isinstance(runs.get("steps"), Seq):
        steps = runs["steps"]
        for step, number in paired(steps, steps.lines):
            if isinstance(step, Map):
                yield "runs", step, number


def uses_entries(document):
    """(value, line) for every `uses:`: a step's, and a job that calls a workflow."""
    jobs = document.get("jobs") if isinstance(document, Map) else None
    if isinstance(jobs, Map):
        for job in jobs.values():
            if isinstance(job, Map) and "uses" in job:
                yield job["uses"], job.lines["uses"]
    for _, step, _ in walk_steps(document):
        if "uses" in step:
            yield step["uses"], step.lines["uses"]


def triggers(document):
    on = document.get("on") if isinstance(document, Map) else None
    if isinstance(on, Map):
        return on, on.lines
    if isinstance(on, Seq):
        return {item: None for item in on}, dict(paired(on, on.lines))
    if isinstance(on, str):
        line = document.lines.get("on", 1)
        return {on: None}, {on: line}
    return {}, {}


def check_file(root, path):
    """Problems in one file, as (path, line, rule, message)."""
    relative = os.path.relpath(path, root)
    with open(path, encoding="utf-8") as handle:
        text = handle.read()
    raw = text.split("\n")
    try:
        document, comment_lines = parse(text)
    except YAMLError as error:
        return [(relative, 1, "yaml", f"unreadable: {error}")]
    problems = []

    def add(line, rule, message):
        problems.append((relative, line, rule, message))

    is_workflow = relative.startswith(".github/workflows/")
    is_release = relative == RELEASE_WORKFLOW
    is_cla = relative == CLA_WORKFLOW

    # pin, allowlist, local
    for value, line in uses_entries(document):
        value = str(value)
        if value.startswith("./"):
            target = os.path.join(root, value[2:])
            if not (os.path.isfile(target) or os.path.isfile(os.path.join(target, "action.yml"))):
                add(line, "local", f"`uses: {value}` names nothing in the tree")
            continue
        if value.startswith("docker://"):
            add(line, "allowlist", f"`uses: {value}` runs a container image")
            continue
        action = "/".join(value.split("@", 1)[0].split("/")[:2])
        if action not in ALLOWED_ACTIONS:
            add(line, "allowlist", f"`{action}` is not on the action allowlist")
        if not PINNED.match(value):
            add(line, "pin", f"`uses: {value}` is not pinned to a full commit SHA")
        elif not VERSION_COMMENT.search(raw[line - 1]):
            add(line, "pin", f"`uses: {value}` has no `# vX.Y.Z` comment naming its version")

    # permissions
    if is_workflow:
        top = document.get("permissions") if isinstance(document, Map) else None
        if "permissions" not in document:
            add(1, "permissions", "no top-level `permissions:`")
        elif isinstance(top, str) and top != "{}" or isinstance(top, Map) and any(
                str(v) in ("write", "write-all") for v in top.values()):
            add(document.lines["permissions"], "permissions",
                "the top-level `permissions:` grants write")
        if isinstance(top, str) and top in ("write-all", "read-all"):
            add(document.lines["permissions"], "permissions",
                f"`permissions: {top}` grants every scope")
        jobs = document.get("jobs")
        if isinstance(jobs, Map):
            for name, job in jobs.items():
                grants = job.get("permissions") if isinstance(job, Map) else None
                if is_cla:
                    if grants == "write-all":
                        add(job.lines["permissions"], "permissions",
                            f"job `{name}` in cla.yml uses `write-all`")
                    elif isinstance(grants, Map):
                        for scope, level in grants.items():
                            if str(level) == "write" and scope not in CLA_ALLOWED_WRITE_SCOPES:
                                add(grants.lines.get(scope, job.lines["permissions"]),
                                    "permissions",
                                    f"job `{name}` in cla.yml grants `{scope}: write`")
                else:
                    writes = grants == "write-all" or isinstance(grants, Map) and any(
                        str(v) == "write" for v in grants.values())
                    if writes and not is_release:
                        add(job.lines["permissions"], "permissions",
                            f"job `{name}` is granted write outside the release workflow")

    # trigger
    if is_workflow:
        on, lines = triggers(document)
        for name in on:
            line = lines.get(name, 1)
            if is_cla:
                if name == "pull_request_target":
                    cfg = on[name]
                    types = cfg.get("types") if isinstance(cfg, Map) else None
                    if isinstance(types, Seq) and "closed" in types:
                        add(cfg.lines.get("types", line), "trigger",
                            "cla.yml `pull_request_target` includes `closed`")
                elif name != "issue_comment":
                    add(line, "trigger", f"unexpected `{name}` trigger in cla.yml")
                continue
            if name in ("schedule", "pull_request_target", "workflow_run"):
                add(line, "trigger", f"`{name}` trigger")
            elif name == "push":
                filters = on[name]
                tags_only = isinstance(filters, Map) and list(filters) == ["tags"]
                if not (is_release and tags_only):
                    add(line, "trigger", "`push` trigger (only the release may run on "
                                         "`push: tags:`)")

    # checkout
    for _, step, _line in walk_steps(document):
        uses = str(step.get("uses", ""))
        if uses.startswith("actions/checkout@"):
            options = step.get("with")
            persists = not (isinstance(options, Map)
                            and str(options.get("persist-credentials")) == "false")
            if persists:
                add(step.lines["uses"], "checkout", "checkout persists its credential")
            if is_cla and isinstance(options, Map) and "ref" in options:
                add(options.lines.get("ref", step.lines["uses"]), "checkout",
                    "cla.yml checkout specifies `ref:` (must stay on base/default branch)")

    # injection
    for _, step, _line in walk_steps(document):
        script = step.get("run")
        if not isinstance(script, str):
            continue
        first = script.first_line if isinstance(script, Block) else step.lines["run"]
        for match in EXPRESSION.finditer(script):
            if UNTRUSTED.search(match.group(1)):
                line = first + script[:match.start()].count("\n")
                add(line, "injection",
                    f"`${{{{{match.group(1).strip()}}}}}` is spliced into a script")

    # secret: every line that is not a YAML comment.
    for number, line in enumerate(raw, start=1):
        if number in comment_lines:
            continue
        code = line if line.lstrip().startswith("#") else strip_comment(line)
        if not is_release:
            secret_re = STORED_SECRET if is_cla else SECRET
            for match in EXPRESSION.finditer(code):
                if secret_re.search(match.group(1)):
                    add(number, "secret", "a secret referenced outside the release workflow")
            if re.match(r"^\s*secrets:\s*inherit\s*$", code):
                add(number, "secret", "`secrets: inherit` hands every secret to a called "
                                      "workflow")

    # environment, build-secret: per job (VM-level isolation).
    jobs = document.get("jobs") if isinstance(document, Map) else None
    if isinstance(jobs, Map):
        for name, job in jobs.items():
            if not isinstance(job, Map):
                continue
            steps = job.get("steps")
            if not isinstance(steps, Seq):
                continue
            grants = job.get("permissions")
            job_writes = grants == "write-all" or isinstance(grants, Map) and any(
                str(v) == "write" for v in grants.values())
            first_secret = None
            build_steps = []
            for step, number in paired(steps, steps.lines):
                if not isinstance(step, Map):
                    continue
                env = step.get("env")
                values = " ".join(str(v) for v in env.values()) if isinstance(env, Map) else ""
                options = step.get("with")
                if isinstance(options, Map):
                    values += " " + " ".join(str(v) for v in options.values())
                script = step.get("run")
                script = script if isinstance(script, str) else ""
                holds = any(STORED_SECRET.search(m.group(1))
                            for m in EXPRESSION.finditer(values + " " + script))
                if holds and first_secret is None:
                    first_secret = number
                    if "environment" not in job:
                        add(number, "environment",
                            f"job `{name}` reads a stored secret and names no environment")
                if BUILDS.search(script):
                    build_steps.append(number)
            privileged = first_secret is not None or "environment" in job or job_writes
            if privileged:
                for number in build_steps:
                    add(number, "build-secret",
                        f"job `{name}` builds on a privileged/secret VM; move the build to a "
                        "separate secret-free, read-only job")

    # xcode: the path, in code or comment, anywhere but the action; and each use of the
    # action names the image its job runs on, so the version it selects is the one declared
    # for that image.
    if relative != XCODE_ACTION:
        for number, line in enumerate(raw, start=1):
            if XCODE_PATH.search(line):
                add(number, "xcode", "an Xcode path outside the select-xcode action")
    jobs = document.get("jobs") if isinstance(document, Map) else None
    if isinstance(jobs, Map):
        for name, job in jobs.items():
            steps = job.get("steps") if isinstance(job, Map) else None
            if not isinstance(steps, Seq):
                continue
            for step in steps:
                if not isinstance(step, Map) or str(step.get("uses")) != XCODE_USES:
                    continue
                options = step.get("with")
                image = options.get("image") if isinstance(options, Map) else None
                if image != job.get("runs-on"):
                    add(step.lines["uses"], "xcode",
                        f"job `{name}` runs on `{job.get('runs-on')}` and selects the Xcode "
                        f"for `{image}`")
    return problems


def files(root):
    found = sorted(glob.glob(os.path.join(root, ".github", "workflows", "*.yml")))
    found += sorted(glob.glob(os.path.join(root, ".github", "actions", "*", "action.yml")))
    return found


def check(root):
    """Every problem under `root`, and the files read."""
    paths = files(root)
    problems = []
    for path in paths:
        problems += check_file(root, path)
    return problems, [os.path.relpath(p, root) for p in paths]


def report(problems, checked):
    for path, line, rule, message in sorted(problems):
        print(f"{path}:{line}: [{rule}] {message}. Fix: {FIXES.get(rule, 'see the header')}.")
    print(f"workflow-policy: {len(problems)} problem(s) in {len(checked)} file(s): "
          + " ".join(checked))


# --------------------------------------------------------------------------- the self-test

# Each case breaks one copy of the real workflows and names the rule that must fire. The
# anchor has to be in the file: a case whose anchor has gone fails, rather than passing
# because nothing changed.
CASES = [
    ("pin", "swift-gate.yml", "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1",
     "actions/checkout@v4"),
    ("pin", "swift-gate.yml", "@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1",
     "@3d3c42e5aac5ba805825da76410c181273ba90b1"),
    ("allowlist", "swift-gate.yml", "actions/cache@", "someone/cache@"),
    ("local", "swift-pr.yml", "./.github/workflows/swift-gate.yml",
     "./.github/workflows/swift-nothing.yml"),
    ("permissions", "swift-pr.yml", "permissions:\n  contents: read\n", ""),
    ("permissions", "swift-pr.yml", "permissions:\n  contents: read\n",
     "permissions:\n  contents: write\n"),
    ("permissions", "swift-gate.yml", "    runs-on: ubuntu-latest\n",
     "    runs-on: ubuntu-latest\n    permissions:\n      contents: write\n"),
    ("trigger", "swift-pr.yml", "  merge_group:\n",
     "  merge_group:\n  schedule:\n    - cron: '0 7 * * *'\n"),
    ("trigger", "swift-pr.yml", "  merge_group:\n",
     "  merge_group:\n  push:\n    branches: [master]\n"),
    ("trigger", "swift-release.yml", "    tags: ['v[0-9]+.[0-9]+.[0-9]+', 'v[0-9]+.[0-9]+.[0-9]+-*']\n",
     "    tags: ['v[0-9]+.[0-9]+.[0-9]+', 'v[0-9]+.[0-9]+.[0-9]+-*']\n    branches: [master]\n"),
    ("trigger", "swift-pr.yml", "  pull_request:\n", "  pull_request_target:\n"),
    ("trigger", "swift-pr.yml", "  merge_group:\n",
     "  merge_group:\n  workflow_run:\n    workflows: [Other]\n"),
    ("checkout", "swift-gate.yml", "          persist-credentials: false\n", ""),
    ("checkout", "swift-compat.yml", "          persist-credentials: false\n",
     "          persist-credentials: true\n"),
    ("secret", "swift-gate.yml", "    env:\n      STRICT:",
     "    env:\n      TOKEN: ${{ secrets.SOMETHING }}\n      STRICT:"),
    ("secret", "swift-pr.yml", "    uses: ./.github/workflows/swift-gate.yml\n",
     "    uses: ./.github/workflows/swift-gate.yml\n    secrets: inherit\n"),
    ("environment", "swift-release.yml", "    environment: release\n", ""),
    ("build-secret", "swift-release.yml", '          DERIVED="$("$BB_APPCAST" public-key)"\n',
     '          DERIVED="$(swift run bb-appcast public-key)"\n'),
    ("build-secret", "swift-release.yml", '          "$BB_APPCAST" add \\\n',
     '          swift run bb-appcast add \\\n'),
    ("build-secret", "swift-release.yml", "          Packaging/sign-app.sh \\\n",
     "          swift build\n          Packaging/sign-app.sh \\\n"),
    ("build-secret", "swift-release.yml",
     '          (cd "$RUNNER_TEMP/release-bundle" && shasum -a 256 -c SHA256SUMS)\n',
     '          swift build\n          (cd "$RUNNER_TEMP/release-bundle" && shasum -a 256 -c SHA256SUMS)\n'),
    ("build-secret", "swift-release.yml",
     '          --background "$DMG_BACKGROUND" \\\n',
     '          swift Packaging/dmg-background.swift "$DMG_BACKGROUND"\n          --background "$DMG_BACKGROUND" \\\n'),
    ("injection", "swift-release.yml", 'TAG="$REQUESTED_TAG"', 'TAG="${{ inputs.tag }}"'),
    ("injection", "swift-release.yml", '          codesign --force --timestamp --sign "$SIGNING_IDENTITY" "$DMG_PATH"\n',
     '          codesign --force --timestamp --sign "$SIGNING_IDENTITY" "${{ steps.dmg.outputs.path }}"\n'),
    ("injection", "swift-gate.yml", "swift format lint --strict",
     "echo ${{ github.event.pull_request.title }}; swift format lint --strict"),
    ("xcode", "swift-gate.yml", "      - name: swift-format\n",
     "      - run: sudo xcode-select -switch /Applications/Xcode_26.6.app\n"
     "      - name: swift-format\n"),
    ("xcode", "swift-compat.yml", "          image: macos-15\n", "          image: macos-26\n"),
    ("permissions", "cla.yml", "      statuses: write",
     "      actions: write\n      statuses: write"),
    ("trigger", "cla.yml", "types: [opened, synchronize, reopened]",
     "types: [opened, synchronize, reopened, closed]"),
    ("checkout", "cla.yml", "          sparse-checkout: Tools/ci\n",
     "          ref: ${{ github.event.pull_request.head.sha }}\n          sparse-checkout: Tools/ci\n"),
    ("secret", "cla.yml", "          GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}\n",
     "          GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}\n          EXTRA: ${{ secrets.SOMETHING }}\n"),
]


def self_test():
    failures = []
    problems, checked = check(ROOT)
    if problems:
        failures.append("the committed workflows do not pass; run the check without "
                        "--self-test for the lines")
    if len(checked) < 4:
        failures.append(f"read only {len(checked)} file(s); the walk is broken")

    with tempfile.TemporaryDirectory() as scratch:
        for rule, name, anchor, replacement in CASES:
            copy = os.path.join(scratch, "tree")
            shutil.rmtree(copy, ignore_errors=True)
            shutil.copytree(os.path.join(ROOT, ".github"), os.path.join(copy, ".github"))
            target = os.path.join(copy, ".github", "workflows", name)
            with open(target, encoding="utf-8") as handle:
                text = handle.read()
            if anchor not in text:
                failures.append(f"[{rule}] the anchor {anchor!r} is not in {name}; update CASES")
                continue
            with open(target, "w", encoding="utf-8") as handle:
                handle.write(text.replace(anchor, replacement, 1))
            found, _ = check(copy)
            fired = {problem[2] for problem in found}
            if rule not in fired:
                failures.append(f"[{rule}] did not fire after {name}: {anchor!r} -> "
                                f"{replacement!r} (fired: {sorted(fired) or 'nothing'})")
            else:
                hit = next(p for p in found if p[2] == rule)
                print(f"ok   [{rule}] {hit[0]}:{hit[1]}: {hit[3]}")

    # The reader itself, on what workflows contain.
    sample = ("on:\n  push:\n    tags: ['v[0-9]+', \"a, b\"]\nenv: {}\njobs:\n  a:\n"
              "    steps:\n      - uses: x/y@" + "0" * 40 + " # v1\n        with:\n"
              "          k: 'v: 1'  # a comment\n      - run: |\n          echo '# not a comment'"
              "\n          echo ${{ x }}\n        name: n\n")
    document, _ = parse(sample)
    steps = document["jobs"]["a"]["steps"]
    if document["on"]["push"]["tags"] != ["v[0-9]+", "a, b"]:
        failures.append("the reader split a quoted flow item")
    if steps[0]["with"]["k"] != "v: 1":
        failures.append("the reader mangled a quoted scalar or kept a comment")
    if "# not a comment" not in steps[1]["run"] or steps[1]["name"] != "n":
        failures.append("the reader mishandled a block scalar")
    if steps[1]["run"].first_line != 12:
        failures.append("the reader put a block scalar on the wrong line")

    for failure in failures:
        print("FAIL: " + failure)
    print(f"workflow-policy self-test: {'failed' if failures else 'passed'} "
          f"({len(CASES)} broken copies)")
    return 1 if failures else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--root", default=ROOT, help="the tree to check (default: this one)")
    parser.add_argument("--self-test", action="store_true",
                        help="break copies of the workflows and check that each rule fires")
    args = parser.parse_args()
    if args.self_test:
        return self_test()
    problems, checked = check(os.path.abspath(args.root))
    report(problems, checked)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
