#!/usr/bin/env python3
"""Extract the Node server's route table into a fixture the parity tests diff against.

The compatibility contract's hardest rule is that a default-configured Swift server exposes
exactly the endpoints the Node server exposes, no more, no less. Verifying that needs ground
truth, and a hand-written list of ~100 routes would be wrong within a week.

So the fixture is generated from httpRoutes.ts. Pass a local checkout of the Node reference
server when regenerating; the parity test fails loudly if the two drift, which is the point.

    python3 Tools/route-table/extract.py /path/to/node-server

Accepts either the repository root, its `packages/server` directory, or `httpRoutes.ts` directly.
Writes Tests/CompatibilityTests/Fixtures/node-route-table.json by default.

Deliberately a regex scanner rather than a TypeScript parser: the table is a flat literal with
a fixed shape, and requiring a Node toolchain to run this would put it out of reach in CI jobs
that only install Swift. If httpRoutes.ts ever stops being a flat literal, this needs to
become a real parse; it will fail loudly rather than silently under-report, because the route
count is asserted below.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
RELATIVE_SOURCE = Path("src/server/api/http/api/v1/httpRoutes.ts")
DESTINATION = REPO_ROOT / "Tests/CompatibilityTests/Fixtures/node-route-table.json"

# Below this, the extraction has silently broken rather than the table having shrunk.
MINIMUM_EXPECTED_ROUTES = 90

NAME = re.compile(r'^name:\s*"[^"]*",?$')
PREFIX = re.compile(r'^prefix:\s*"([^"]*)",?$')
METHOD = re.compile(r"^method:\s*HttpMethod\.(\w+),?$")
PATH = re.compile(r'^path:\s*"([^"]*)",?$')


def extract(text: str) -> list[dict]:
    lines = text.splitlines()

    # Only the `api` definition. The `ui` definition below it serves the bundled web UI at
    # the root, which is not part of the client contract.
    start = next(i for i, line in enumerate(lines) if "static api: HttpDefinition" in line)
    end = next(i for i, line in enumerate(lines) if "static ui: HttpDefinition" in line)

    routes = []
    prefix = ""
    pending_method = None

    for line in lines[start:end]:
        stripped = line.strip()

        # A group's `name` always precedes its optional `prefix`, so resetting here is what
        # keeps a prefix-less group (General) from inheriting the previous group's prefix.
        if NAME.match(stripped):
            prefix = ""
            continue

        match = PREFIX.match(stripped)
        if match:
            prefix = match.group(1)
            continue

        match = METHOD.match(stripped)
        if match:
            pending_method = match.group(1)
            continue

        match = PATH.match(stripped)
        if match and pending_method:
            components = [c for c in ["api", "v1", prefix, match.group(1)] if c]
            routes.append({"method": pending_method, "path": "/" + "/".join(components)})
            pending_method = None

    return routes


def resolve_source(path: Path) -> Path | None:
    if path.is_file():
        return path
    for candidate in (
        path / RELATIVE_SOURCE,
        path / "packages/server" / RELATIVE_SOURCE,
    ):
        if candidate.is_file():
            return candidate
    return None


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Extract the Node reference server's v1 route table into a JSON fixture."
    )
    parser.add_argument(
        "source",
        type=Path,
        help="Path to a checkout of the Node reference server (repo root, packages/server, or httpRoutes.ts).",
    )
    parser.add_argument(
        "--output",
        type=Path,
        default=DESTINATION,
        help=f"Destination JSON path (default: {DESTINATION.relative_to(REPO_ROOT)}).",
    )
    args = parser.parse_args()

    source = resolve_source(args.source)
    if source is None:
        print(
            f"Cannot find {RELATIVE_SOURCE} under {args.source}. Pass the path to a checkout "
            "of the Node reference server (repo root, packages/server, or httpRoutes.ts).",
            file=sys.stderr,
        )
        return 1

    routes = extract(source.read_text())

    if len(routes) < MINIMUM_EXPECTED_ROUTES:
        print(
            f"Only extracted {len(routes)} routes, expected at least "
            f"{MINIMUM_EXPECTED_ROUTES}. httpRoutes.ts has probably changed shape; fix this "
            f"script rather than lowering the floor.",
            file=sys.stderr,
        )
        return 1

    # Duplicate (method, path) pairs would make the parity set comparison lie about coverage.
    seen = set()
    for route in routes:
        key = (route["method"], route["path"])
        if key in seen:
            print(f"Duplicate route in the Node table: {key}", file=sys.stderr)
            return 1
        seen.add(key)

    output = args.output
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps(routes, indent=2) + "\n")
    try:
        shown = output.resolve().relative_to(REPO_ROOT)
    except ValueError:
        shown = output
    print(f"Wrote {len(routes)} routes to {shown}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
