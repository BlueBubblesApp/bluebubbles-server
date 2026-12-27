#!/usr/bin/env python3
"""Verify that Package.swift describes the module graph the code has, in the direction it should.

Two checks, both invisible to the compiler and to ``swift build``.

Drift: the declared set is the imported set
-------------------------------------------
* **Declared but never imported.** A dead edge is worse than no edge, because it silently
  widens what a target is *allowed* to import: a dependency nobody uses is one somebody can
  start using without touching the manifest.

* **Imported but never declared.** This compiles only because some *other* target happens to
  pull the module in transitively, so removing an unrelated edge breaks it for a reason
  nothing in its manifest entry hints at.

Direction: the layering table
-----------------------------
Matching imports to declarations says nothing about whether an edge should exist. Declare
BBHTTPAPI on BBInterfaces and import it, and the drift check is satisfied: the domain layer
now reaches a status code. ``LAYERS`` is the table of what a target must never reach, checked
against the TRANSITIVE closure of its declared dependencies, because the Swift compiler
resolves any module reachable through another and a path two hops long breaks the layering as
surely as a direct edge. A violation prints the path, so the edge to cut is visible.

A rule names either what a target must not reach (``forbid``) or the only things it may
(``only``), each with the reason. A rule marked ``direct`` is checked against the target's OWN
declared edges instead. That is the form for a module that has to stand on a layer which
reaches the refused node, as the MCP endpoint stands on the domain layer and the domain layer
reads chat.db: the closure cannot refuse what its own foundation needs, but the drift check
makes the declared edges the imported modules, so refusing the edge refuses the ``import``,
and with it every type that module declares. A path today's graph has and the rule is meant to refuse goes
in ``LAYER_EXCEPTIONS`` with the reason it stands and what would end it; an exception the graph
no longer needs fails the check, so the list cannot outlive its reason. The closure follows this
manifest's edges, so a rule about an external package names the package a target would have to
DECLARE, which the drift check makes the same as the package it would import.

An SDK module is no node in that graph, so the layering table cannot refuse one: a target
reaches SwiftUI by writing the import. ``SDK_IMPORTS_REFUSED`` names the SDK modules a target
must not import, with the reason, and is checked against the target's own files.

Usage
-----
    python3 Tools/package-graph/check.py            # report drift and layering, exit 1 if any
    python3 Tools/package-graph/check.py --self-test # exercise the scanner and the layer check
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from collections import deque
from dataclasses import dataclass

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

# Modules that ship with the platform or the toolchain. Importing one needs no manifest
# entry, so they are excluded from both directions of the comparison.
#
# An explicit list rather than a heuristic, and the script FAILS on an unrecognized module
# instead of assuming it is a system one. That is the fail-closed direction: a genuinely
# undeclared package dependency must not be waved through because it looked SDK-ish.
SDK_MODULES = {
    "AVFoundation", "AppKit", "Carbon", "Charts", "Compression", "Contacts", "CoreGraphics",
    "CoreImage", "CoreLocation",
    "CoreServices", "CryptoKit", "Darwin", "Dispatch", "Foundation", "FoundationNetworking",
    "IOKit",
    # Public since macOS 15.1; weakly linked by the toolchain because the deployment target
    # is below it, which `GenmojiGeneration.swift` relies on and `otool -L` shows as `(weak)`.
    "ImagePlayground",
    "ImageIO", "Network", "Metal", "ObjectiveC", "Observation", "Security", "ServiceManagement", "SwiftUI",
    "Testing", "UniformTypeIdentifiers", "UserNotifications", "WebKit", "fcntl", "notify", "os",
}

# SDK modules a target must not import, with the reason. The layering table cannot say this:
# an SDK module is no node in the manifest's graph, so a target reaches SwiftUI by writing
# `import SwiftUI` and nothing else. Checked against the target's own files.
SDK_IMPORTS_REFUSED: dict[str, dict[str, str]] = {
    "BlueBubblesAppCore": {
        "SwiftUI":
            "touching a SwiftUI View from a test process traps, and the app's models and "
            "decisions are a target of their own so their tests build without the views",
        "WebKit": "the reference window's web view is the app's, beside its other views",
    },
}

# Targets that are LINKED but never imported, with the reason. A C target whose only job is
# to run a constructor exports no Swift module, so "declared but not imported" is its normal
# and correct state.
LINK_ONLY = {
    "HelperBootstrap":
        "four lines of C providing the dylib constructor; nothing to import",
    "HelperBootstrapFaceTime":
        "the FaceTime dylib's constructor, same shape as HelperBootstrap",
}


def dump_package() -> dict:
    return json.loads(
        subprocess.check_output(["swift", "package", "dump-package"], cwd=REPO_ROOT)
    )


# What a build-tool plugin may import. A plugin is compiled against the toolchain's plugin API
# and runs at build time; it is no module of the graph, and nothing imports it.
PLUGIN_MODULES = {"Foundation", "PackagePlugin"}


def target_path(target: dict) -> str:
    """Where a target's sources live, applying SwiftPM's defaults."""
    if target.get("path"):
        return os.path.join(REPO_ROOT, target["path"])
    root = {"test": "Tests", "plugin": "Plugins"}.get(target["type"], "Sources")
    return os.path.join(REPO_ROOT, root, target["name"])


def is_plugin(target: dict) -> bool:
    """A build-tool plugin. Its dependencies are the programs it runs, never modules it
    imports, so they are not compared with its imports, and it stands in no layer."""
    return target["type"] == "plugin"


def declared_dependencies(target: dict) -> set[str]:
    """The module names a target's manifest entry says it may import.

    Every external product in this graph vends a module of the same name, which is asserted
    below rather than assumed; see `verify_product_naming`.
    """
    names: set[str] = set()
    for dependency in target["dependencies"]:
        if "byName" in dependency and dependency["byName"][0]:
            names.add(dependency["byName"][0])
        elif "target" in dependency and dependency["target"][0]:
            names.add(dependency["target"][0])
        elif "product" in dependency and dependency["product"][0]:
            names.add(dependency["product"][0])
    return names


IMPORT = re.compile(
    r"""^\s*
        (?:@[\w()]+\s+)?                                    # @_exported, @testable
        import\s+
        (?:struct|class|enum|protocol|func|typealias|var|let)?\s*
        ([A-Za-z_][A-Za-z0-9_]*)                            # the module
    """,
    re.VERBOSE,
)
CONDITION_START = re.compile(r"^\s*#(if|elseif)\s+(.*)$")
CONDITION_ELSE = re.compile(r"^\s*#else\b")
CONDITION_END = re.compile(r"^\s*#endif\b")


def imports_in_file(path: str) -> set[str]:
    """Every module a file imports unconditionally.

    An import guarded by `#if canImport(X)` is skipped: that is the idiom for a module which
    may not exist on the platform being compiled for, and requiring a manifest entry for one
    would be requiring a dependency that cannot be satisfied. `BBEvents` imports
    `FoundationNetworking` this way. Any OTHER condition (`#if DEBUG` most of all) still
    requires a declaration, because that import does have to resolve somewhere.
    """
    found: set[str] = set()
    conditions: list[str] = []
    with open(path, errors="ignore") as handle:
        for line in handle:
            if CONDITION_END.match(line):
                if conditions:
                    conditions.pop()
                continue
            start = CONDITION_START.match(line)
            if start:
                if start.group(1) == "elseif" and conditions:
                    conditions.pop()
                conditions.append(start.group(2))
                continue
            if CONDITION_ELSE.match(line):
                if conditions:
                    conditions[-1] = ""
                continue
            match = IMPORT.match(line)
            if not match:
                continue
            module = match.group(1)
            if any(f"canImport({module})" in condition for condition in conditions):
                continue
            found.add(module)
    return found


def imports_in_target(target: dict) -> set[str]:
    root = target_path(target)
    found: set[str] = set()
    for directory, _, files in os.walk(root):
        for name in files:
            if name.endswith(".swift"):
                found |= imports_in_file(os.path.join(directory, name))
    return found


def verify_product_naming(package: dict, used: set[str]) -> list[str]:
    """Assert the assumption `declared_dependencies` rests on.

    Every `.product(name:package:)` in this manifest vends a module of the same name, which
    is what lets the comparison treat product names and module names as one namespace. If a
    future dependency breaks that (a product vending a differently-named module) the
    comparison would silently report a false missing import, so it is checked rather than
    trusted.
    """
    problems = []
    for target in package["targets"]:
        if is_plugin(target):
            continue
        for dependency in target["dependencies"]:
            product = dependency.get("product")
            if not product or not product[0]:
                continue
            name = product[0]
            if name not in used and name not in LINK_ONLY:
                problems.append(
                    f"product '{name}' (declared on {target['name']}) is never imported "
                    f"under that name; if it vends a module with a different name, this "
                    f"script's product-name-equals-module-name assumption no longer holds"
                )
    return problems


# MARK: - Layering

# Every target a rule's `*` source covers: libraries and executables, never a test target or
# the test support under Tests/, which may reach whatever they exercise.
EVERY_TARGET = "*"

# The targets that make up the two injected dylibs. Built arm64e and loaded into Messages and
# FaceTime, so what they reach is loaded into Apple's process (AGENTS.md rule 4).
HELPER_TARGETS = frozenset({
    "BlueBubblesHelper", "BlueBubblesFaceTimeHelper", "HelperShared", "HelperObjC",
    "HelperBootstrap", "HelperBootstrapFaceTime",
})


@dataclass(frozen=True)
class Layer:
    """One rule of the layering table.

    ``forbid`` names what no source may reach; ``only`` names everything a source may reach,
    which is the stricter form and the one a leaf uses. ``direct`` confines the rule to the
    source's declared edges, for a refusal the closure cannot make (see the module header). A node is a target name, or
    ``package:<identity>`` for an external package (the identity is the lower-cased last path
    component of its URL, as ``swift package dump-package`` reports it).
    """

    name: str
    sources: frozenset[str]
    reason: str
    forbid: frozenset[str] = frozenset()
    only: frozenset[str] | None = None
    except_sources: frozenset[str] = frozenset()
    direct: bool = False


LAYERS: tuple[Layer, ...] = (
    # Foundation leaves.
    Layer(
        "core-is-a-leaf", frozenset({"BBCore"}), only=frozenset(),
        reason="every target links BBCore, so whatever it reaches every target reaches, the "
               "helper's tests and the release tools included; it holds primitives that need "
               "Foundation and nothing else",
    ),
    Layer(
        "contract-is-a-leaf", frozenset({"BBPrivateAPIContract"}), only=frozenset(),
        reason="compiled into the dylibs injected into Messages and FaceTime, so whatever it "
               "reaches is loaded into Apple's process",
    ),
    Layer(
        "typedstream-shim-is-a-leaf", frozenset({"BBTypedStreamShim"}), only=frozenset(),
        reason="the Objective-C barrier around NSUnarchiver, which has nothing to link",
    ),
    Layer(
        "nothing-ships-nsunarchiver", frozenset({EVERY_TARGET}),
        except_sources=frozenset({"BBTypedStreamShim"}), forbid=frozenset({"BBTypedStreamShim"}),
        reason="NSUnarchiver instantiates whatever class an archive names, and a message body "
               "is a stranger's input; the server reads typedstream with TypedStreamReader, and "
               "the shim is the reference the tests hold that reader to",
    ),
    Layer(
        "parity-is-a-leaf", frozenset({"BBParity"}), only=frozenset(),
        reason="it diffs two JSON documents; ParityTool runs it against a server it does not "
               "link, and a judge that shared code with what it judges would share its bugs",
    ),
    Layer(
        "license-is-a-leaf", frozenset({"BBLicenseModel"}),
        only=frozenset({"BBCore", "package:swift-crypto"}),
        reason="the entitlement vocabulary, with no I/O; the route table declares tiers from "
               "it, so anything it reached would sit under every route",
    ),
    Layer(
        "route-contract-is-a-leaf", frozenset({"BBRouteContract"}), only=frozenset({"BBCore"}),
        reason="what each route reads and answers with, declared below both the route table "
               "and the domain layer that read it; anything it reached would sit under both",
    ),
    Layer(
        "http-client-is-a-leaf", frozenset({"BBHTTPClient"}), only=frozenset({"BBCore"}),
        reason="every outbound client of every layer takes the one transport from it, so "
               "anything it reached would sit under Google, the license, the update feed, the "
               "tool downloader and the webhooks alike",
    ),
    Layer(
        "host-info-is-a-leaf", frozenset({"BBHostInfo"}), only=frozenset({"BBCore"}),
        reason="the connection methods and the built-in manifests take a LAN address from it; "
               "anything more would hand them back the system layer it was split out of",
    ),
    Layer(
        "certificates-is-a-leaf", frozenset({"BBCertificates"}),
        only=frozenset({"BBCore", "package:swift-certificates", "package:swift-asn1",
                        "package:swift-crypto", "package:swift-log"}),
        reason="the listener and the app's import sheet take the PEM pair from it; anything "
               "more would hand the listener back the system layer it was split out of",
    ),
    Layer(
        "genmoji-is-a-leaf", frozenset({"BBGenmoji"}),
        only=frozenset({"BBCore", "package:swift-log"}),
        reason="Image Playground and the sheet's AppKit host, for the Genmoji interface and "
               "the composition root only; it needs nothing of the server to drive them",
    ),
    Layer(
        "imessage-model-is-a-leaf", frozenset({"BBIMessageModel"}),
        only=frozenset({"BBCore", "package:swift-log"}),
        reason="the chat.db row types and the message filter vocabulary, named by modules that "
               "read a row and must not be able to run a reader; anything it reached, those "
               "modules would link",
    ),
    Layer(
        "media-facts-is-a-leaf", frozenset({"BBMediaFacts"}), only=frozenset(),
        reason="the serializers report what it reads and the media converters perform what it "
               "decides; anything it reached would sit under both, and under the event bus "
               "and the socket transport above the serializers",
    ),
    Layer(
        "catalog-is-a-leaf", frozenset({"BBPrivateAPICatalog"}),
        only=frozenset({"BBPrivateAPIContract", "BBLicenseModel", "BBCore", "package:swift-crypto"}),
        reason="which Private API capabilities exist and the floor each needs: data the app "
               "reads without starting anything",
    ),
    Layer(
        "helper-links-the-contract-only", HELPER_TARGETS,
        only=HELPER_TARGETS | {"BBPrivateAPIContract"},
        reason="these are the dylibs injected into Messages and FaceTime; nothing of the "
               "server may be loaded into Apple's process",
    ),
    # What every service stands on.
    Layer(
        "service-foundation", frozenset({"BBDiagnostics", "BBPersistence", "BBSettings",
                                         "BBServiceKit"}),
        only=frozenset({"BBCore", "BBDiagnostics", "BBPersistence", "BBSettings",
                        "package:grdb.swift", "package:swift-log"}),
        reason="every service stands on these, and BBServiceKit is the plugin-facing surface: "
               "whatever it reaches, a plugin links, and a feature module here would sit "
               "under every service",
    ),
    # The domain layer and the transports either side of it.
    Layer(
        "domain-below-transport", frozenset({"BBInterfaces"}),
        forbid=frozenset({"BBHTTPAPI", "BBHandlers", "BBSocketIO", "BBOpenAPI", "BBTooling",
                          "BBMCP", "package:hummingbird", "package:hummingbird-websocket"}),
        reason="the domain layer is shared by the HTTP handlers, the socket, the MCP endpoint "
               "and the app, so it throws InterfaceError and never names a status code; the "
               "tool downloader is a service's (docs/agents/architecture.md)",
    ),
    Layer(
        "mcp-is-not-a-transport", frozenset({"BBMCP"}),
        forbid=frozenset({"BBHTTPAPI", "BBHandlers", "BBSocketIO", "BBHTTPServer", "BBOpenAPI",
                          "BBTooling", "BBProxy", "package:hummingbird",
                          "package:hummingbird-websocket"}),
        reason="the MCP endpoint is handed a request a route has already admitted and "
               "authenticated, and answers with a status, headers and a body; reaching the "
               "router or a listener would let it serve a request no access check had seen",
    ),
    Layer(
        "mcp-reads-through-the-interfaces", frozenset({"BBMCP"}), direct=True,
        forbid=frozenset({"BBIMessage", "BBPersistence", "BBAppStore", "package:grdb.swift"}),
        reason="an assistant's read has to resolve a chat identifier by the match plan, take "
               "text from the body, widen a search with the index and never reach a file, and "
               "the interfaces already do each; a reader named here would be a second read "
               "path that relearns them. Direct, because BBInterfaces reaches all four: the row "
               "types come from BBIMessageModel instead, and a reader is a name BBMCP cannot "
               "import",
    ),
    Layer(
        "http-below-domain", frozenset({"BBHTTPAPI", "BBOpenAPI"}),
        forbid=frozenset({"BBIMessage", "BBContacts", "BBPrivateAPI", "BBAppleScript",
                          "BBEvents", "BBServiceKit", "BBSerialization", "BBInterfaces",
                          "BBHandlers"}),
        reason="the route table, the middleware and the envelope, and nothing from the domain: "
               "the controllers in BBHandlers are where the domain is reachable, and "
               "OpenAPITool builds the document without the chat.db repositories",
    ),
    Layer(
        "socket-below-domain", frozenset({"BBSocketIO"}),
        forbid=frozenset({"BBIMessage", "BBInterfaces", "BBHandlers"}),
        reason="a transport carries events it is handed; it does not read chat.db or call "
               "the domain layer",
    ),
    Layer(
        "serializers-are-handed-rows", frozenset({"BBSerialization"}),
        forbid=frozenset({"BBIMessage", "BBPersistence", "package:grdb.swift"}),
        reason="a serializer projects the rows it is handed into wire JSON; the row types are "
               "BBIMessageModel's, and reaching a reader would put chat.db under the event bus "
               "and the socket transport that sit above it",
    ),
    Layer(
        "listener-below-domain", frozenset({"BBHTTPServer"}),
        forbid=frozenset({"BBInterfaces", "BBHandlers", "BBPrivateAPI", "BBAppleScript",
                          "BBProxy", "BBTooling", "BBSystem"}),
        reason="the listener binds a port and serves the router it is handed; what a route "
               "does is the domain's, and a listener that reached it could answer a request "
               "itself. It configures TLS from BBCertificates, never the system layer",
    ),
    Layer(
        "media-reads-files-not-rows", frozenset({"BBMedia"}),
        forbid=frozenset({"BBIMessage", "BBSerialization", "BBTypedStreamShim",
                          "package:grdb.swift"}),
        reason="a conversion needs a file's header facts and the delivery decision, which are "
               "BBMediaFacts'; a chat.db row is the domain layer's to hand it",
    ),
    Layer(
        "audit-reached-through-a-protocol", frozenset({"BBAuth", "BBHTTPAPI", "BBHTTPServer"}),
        forbid=frozenset({"BBAudit"}),
        reason="the auth layer and the transport record what they know through a protocol "
               "declared beside the fact, translated into an audit record in AuditWiring.swift; "
               "linking BBAudit would let them build records, and the actor beside them, "
               "themselves (AGENTS.md, 'An audit event kind')",
    ),
    Layer(
        "metrics-read-counters-only", frozenset({"BBMetrics"}),
        forbid=frozenset({"BBInterfaces", "BBHandlers", "BBSocketIO", "BBPrivateAPI",
                          "BBServiceKit", "BBProxy", "BBTooling"}),
        reason="the sampler reads numbers through closures the composition root supplies; "
               "naming a producer would let it reach into the service it is measuring",
    ),
    Layer(
        "handlers-below-root", frozenset({"BBHandlers"}),
        forbid=frozenset({"BBSocketIO", "BBTooling", "BBProxy", "BBBuiltIns"}),
        reason="a controller parses, calls one interface and serializes; the tool downloader, "
               "the connection methods and the service manifests are the composition root's "
               "to wire",
    ),
    # The release tools and the top of the graph.
    Layer(
        "appcast-tool-opens-no-database", frozenset({"AppcastTool", "BBUpdates"}),
        forbid=frozenset({"BBIMessage", "BBPersistence", "BBSerialization",
                          "package:grdb.swift"}),
        reason="AppcastTool is the release CLI that writes the appcast and BBUpdates is all it "
               "links; neither has a database to open",
    ),
    Layer(
        "app-core-below-the-views", frozenset({"BlueBubblesAppCore"}),
        forbid=frozenset({"BlueBubblesApp", "BlueBubblesServerCore", "package:sparkle"}),
        reason="the app's models and decisions are their own target so a test of them builds "
               "without the views; reaching the app, the composition root or the updater "
               "would bring back what the split took out. It imports no SwiftUI either, which "
               "`SDK_IMPORTS_REFUSED` holds, since an SDK module is no node in this graph",
    ),
    Layer(
        "docs-generator-ships-nowhere", frozenset({EVERY_TARGET}),
        except_sources=frozenset({"DocsTool", "BBDocsTests"}),
        forbid=frozenset({"BBDocs"}),
        reason="the documentation generator links most of the domain to read its declarations, "
               "and only `bb-docs` and the test that runs its check need it; a product that "
               "reached it would ship a document renderer and everything it reads",
    ),
    Layer(
        "lint-configuration-ships-nowhere", frozenset({EVERY_TARGET}),
        except_sources=frozenset({"BBDocs", "DocsTool", "BBDocsTests", "SourcePolicyTests"}),
        forbid=frozenset({"BBLintConfiguration"}),
        reason="it reads `.swiftlint.yml` for the documentation generator and the policy test "
               "that holds the lint's exceptions; a product that reached it would ship a "
               "reader for a file no installed server has",
    ),
    Layer(
        "root-is-the-top", frozenset({EVERY_TARGET}),
        except_sources=frozenset({"BlueBubblesApp", "BlueBubblesServer"}),
        forbid=frozenset({"BlueBubblesServerCore", "BlueBubblesApp", "BlueBubblesServer"}),
        reason="the composition root builds the graph and the two executables run it; a "
               "library that reached them would be composing itself, and the release tools "
               "must build without the server",
    ),
)

# Paths today's graph has that a rule refuses, each with why it stands and what would end it.
# Keyed by (rule, source, reached). One the graph no longer needs fails the check.
LAYER_EXCEPTIONS: dict[tuple[str, str, str], str] = {}


def refused_sdk_imports(
    package: dict, refusals: dict[str, dict[str, str]] | None = None
) -> list[str]:
    """Every file that imports an SDK module its target refuses, and every stale entry."""
    if refusals is None:
        refusals = SDK_IMPORTS_REFUSED
    targets = {target["name"]: target for target in package["targets"]}
    problems: list[str] = []
    for name, modules in sorted(refusals.items()):
        target = targets.get(name)
        if target is None:
            problems.append(f"SDK_IMPORTS_REFUSED names '{name}', which this manifest does not have")
            continue
        for module in sorted(modules):
            if module not in SDK_MODULES:
                problems.append(f"SDK_IMPORTS_REFUSED refuses '{module}', which is not an SDK module")
        root = target_path(target)
        for directory, _, files in os.walk(root):
            for file in sorted(files):
                if not file.endswith(".swift"):
                    continue
                path = os.path.join(directory, file)
                for module in sorted(imports_in_file(path) & set(modules)):
                    problems.append(
                        f"{os.path.relpath(path, REPO_ROOT)} imports {module}, which {name} "
                        f"refuses: {modules[module]}")
    return problems


def package_identity(dependency: dict) -> str | None:
    """The identity of one entry of the manifest's package dependency list."""
    for value in dependency.values():
        if isinstance(value, list) and value and isinstance(value[0], dict):
            identity = value[0].get("identity")
            if identity:
                return str(identity).lower()
    return None


def is_test_target(target: dict) -> bool:
    """A test target, or test support that lives under Tests/ as a regular target."""
    path = target.get("path") or ""
    return target["type"] == "test" or path.startswith("Tests/") or path == "Tests"


def dependency_graph(package: dict) -> dict[str, set[str]]:
    """Each target's direct edges, external products folded to their package's node."""
    local = {target["name"] for target in package["targets"]}
    graph: dict[str, set[str]] = {}
    for target in package["targets"]:
        edges: set[str] = set()
        for dependency in target["dependencies"]:
            if "product" in dependency and dependency["product"][0]:
                edges.add(f"package:{str(dependency['product'][1]).lower()}")
            elif "target" in dependency and dependency["target"][0]:
                edges.add(dependency["target"][0])
            elif "byName" in dependency and dependency["byName"][0]:
                name = dependency["byName"][0]
                # A by-name dependency on something that is not a local target is a product
                # whose package SwiftPM resolves by name; keep it as its own node.
                edges.add(name if name in local else f"product:{name}")
        graph[target["name"]] = edges
    return graph


def reach(graph: dict[str, set[str]], source: str) -> dict[str, str | None]:
    """Every node reachable from ``source``, each mapped to the node it was first reached from.

    Breadth first, so following the parents back gives a shortest path, which is the one a
    violation prints.
    """
    parents: dict[str, str | None] = {source: None}
    queue = deque([source])
    while queue:
        node = queue.popleft()
        for neighbor in sorted(graph.get(node, ())):
            if neighbor not in parents:
                parents[neighbor] = node
                queue.append(neighbor)
    del parents[source]
    return parents


def path_to(parents: dict[str, str | None], source: str, node: str) -> list[str]:
    path = [node]
    while path[-1] != source:
        parent = parents[path[-1]]
        path.append(source if parent is None else parent)
    return list(reversed(path))


@dataclass(frozen=True)
class Violation:
    rule: Layer
    source: str
    reached: str
    path: tuple[str, ...]


def check_layers(
    package: dict,
    layers: tuple[Layer, ...] = LAYERS,
    exceptions: dict[tuple[str, str, str], str] | None = None,
) -> tuple[list[Violation], list[str]]:
    """Every path a rule refuses, and every problem with the table itself.

    A rule or an exception that names a target or a package this manifest does not have is a
    problem rather than a pass: a renamed target would otherwise turn its rule into one that
    can never fail.
    """
    if exceptions is None:
        exceptions = LAYER_EXCEPTIONS
    targets = {target["name"]: target for target in package["targets"]}
    packages = {
        identity for identity in map(package_identity, package.get("dependencies", []))
        if identity
    }
    graph = dependency_graph(package)

    def known(node: str) -> bool:
        if node.startswith("package:"):
            return node[len("package:"):] in packages
        return node in targets

    problems: list[str] = []
    names = [layer.name for layer in layers]
    for duplicate in sorted({name for name in names if names.count(name) > 1}):
        problems.append(f"rule '{duplicate}' is declared more than once")

    violations: list[Violation] = []
    used: set[tuple[str, str, str]] = set()
    for layer in layers:
        if (layer.only is None) == (not layer.forbid):
            problems.append(f"rule '{layer.name}' needs exactly one of forbid and only")
            continue
        named = (layer.sources - {EVERY_TARGET}) | layer.except_sources | layer.forbid
        named |= layer.only or frozenset()
        for node in sorted(named):
            if not known(node):
                problems.append(f"rule '{layer.name}' names '{node}', which this manifest "
                                f"does not have")

        if EVERY_TARGET in layer.sources:
            sources = {
                name for name, target in targets.items()
                if not is_test_target(target) and not is_plugin(target)
            } - layer.except_sources
        else:
            sources = set(layer.sources) & set(targets)

        for source in sorted(sources):
            if layer.direct:
                parents: dict[str, str | None] = dict.fromkeys(graph.get(source, ()))
            else:
                parents = reach(graph, source)
            if layer.only is not None:
                refused = set(parents) - layer.only
            else:
                refused = set(parents) & layer.forbid
            for node in sorted(refused):
                key = (layer.name, source, node)
                if key in exceptions:
                    used.add(key)
                    continue
                violations.append(Violation(
                    layer, source, node, tuple(path_to(parents, source, node))))

    rules = {layer.name for layer in layers}
    for key in sorted(exceptions):
        rule, source, node = key
        if rule not in rules:
            problems.append(f"exception {key} names no rule in LAYERS")
        elif key not in used:
            problems.append(f"exception {key} is no longer needed: {source} does not reach "
                            f"{node}. Remove it")
    return violations, problems


def report_layers(violations: list[Violation], problems: list[str]) -> None:
    if violations:
        print("Layering violated")
        print("  A target reaches something its layer must not, directly or through another "
              "target.\n")
        for violation in violations:
            print(f"  {violation.source} reaches {violation.reached}")
            print(f"      {' -> '.join(violation.path)}")
            print(f"      {violation.rule.name}: {violation.rule.reason}")
        print()
        print("  Cut an edge on that path. If the path has to stay, add it to "
              "LAYER_EXCEPTIONS with\n  the reason it stands and what would end it.\n")
    if problems:
        print("Layering table is out of date")
        for problem in problems:
            print(f"  - {problem}")
        print()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--self-test", action="store_true", help="exercise the scanner")
    arguments = parser.parse_args()

    if arguments.self_test:
        return self_test()

    package = dump_package()
    local = {target["name"] for target in package["targets"]}

    all_imports: set[str] = set()
    undeclared: list[tuple[str, list[str]]] = []
    unused: list[tuple[str, list[str]]] = []
    unknown: list[tuple[str, list[str]]] = []

    plugin_imports: list[str] = []
    for target in sorted(package["targets"], key=lambda t: t["name"]):
        name = target["name"]
        found = imports_in_target(target)
        if is_plugin(target):
            if not found:
                plugin_imports.append(f"plugin {name} has no Swift file under its path")
            for module in sorted(found - PLUGIN_MODULES):
                plugin_imports.append(
                    f"plugin {name} imports {module}; a build-tool plugin imports only "
                    f"{', '.join(sorted(PLUGIN_MODULES))}")
            continue
        all_imports |= found
        declared = declared_dependencies(target)

        wanted = {module for module in found if module != name and module not in SDK_MODULES}
        missing = sorted(wanted - declared)
        if missing:
            undeclared.append((name, missing))

        dead = sorted(
            module for module in declared - found
            if module not in LINK_ONLY
        )
        if dead:
            unused.append((name, dead))

        strangers = sorted(
            module for module in wanted
            if module not in local and module not in declared
        )
        if strangers:
            unknown.append((name, strangers))

    naming = verify_product_naming(package, all_imports)
    violations, layer_problems = check_layers(package)
    refused = refused_sdk_imports(package) + plugin_imports

    if not (undeclared or unused or naming or violations or layer_problems or refused):
        print(f"Package graph is consistent: {len(package['targets'])} targets, "
              f"no drift in either direction, and all {len(LAYERS)} layering rules hold.")
        return 0

    report_layers(violations, layer_problems)
    if refused:
        print("SDK import refused")
        for problem in refused:
            print(f"  - {problem}")
        print()
    if not (undeclared or unused or naming):
        print("Fix Package.swift, or the table, in")
        print(f"  {os.path.relpath(os.path.abspath(__file__), REPO_ROOT)}")
        return 1

    if unused:
        print("Declared but never imported")
        print("  A dead edge widens what the target is allowed to import. Remove it.\n")
        for name, modules in unused:
            print(f"  {name}")
            for module in modules:
                print(f"      - {module}")
        print()

    if undeclared:
        print("Imported but never declared")
        print("  These compile only because something else pulls them in transitively.\n")
        for name, modules in undeclared:
            print(f"  {name}")
            for module in modules:
                marker = "" if module in local else "   (external product)"
                print(f"      + {module}{marker}")
        print()

    if naming:
        print("Product naming assumption violated")
        for problem in naming:
            print(f"  - {problem}")
        print()

    print("Fix Package.swift, or add a documented entry to SDK_MODULES / LINK_ONLY in")
    print(f"  {os.path.relpath(os.path.abspath(__file__), REPO_ROOT)}")
    return 1


def self_test() -> int:
    """Exercise the import scanner against the forms this repository actually uses.

    The scanner is the part with the real risk: a regex that quietly stops matching
    `@_exported import struct X.Y` would turn this check into one that always passes.
    """
    import tempfile

    source = """
//  A comment mentioning import NotAModule
import Foundation
import BBSettings
@_exported import struct BBSettings.PasswordPolicy
@testable import BBAuth
  import GRDB

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

#if DEBUG
  import DebugOnlyModule
#endif

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
"""
    expected = {
        "Foundation", "BBSettings", "BBAuth", "GRDB", "DebugOnlyModule", "Glibc",
    }

    with tempfile.TemporaryDirectory() as directory:
        path = os.path.join(directory, "Sample.swift")
        with open(path, "w") as handle:
            handle.write(source)
        actual = imports_in_file(path)

    if actual != expected:
        print("FAIL: import scanner")
        print(f"  expected: {sorted(expected)}")
        print(f"  actual:   {sorted(actual)}")
        print(f"  missing:  {sorted(expected - actual)}")
        print(f"  extra:    {sorted(actual - expected)}")
        return 1

    print("Import scanner self-test passed.")
    return self_test_layers()


def synthetic_package(targets: dict[str, list[str]], tests: set[str] | None = None) -> dict:
    """A manifest dump in the shape `swift package dump-package` prints.

    A dependency spelled ``"Package/Product"`` is an external product; anything else is a
    local target. A target named in ``tests`` is a test target.
    """
    tests = tests or set()
    packages: set[str] = set()
    entries = []
    for name, dependencies in targets.items():
        edges = []
        for dependency in dependencies:
            if "/" in dependency:
                package_name, product = dependency.split("/")
                packages.add(package_name)
                edges.append({"product": [product, package_name, None, None]})
            else:
                edges.append({"byName": [dependency, None]})
        entries.append({
            "name": name, "type": "test" if name in tests else "regular", "path": None,
            "dependencies": edges,
        })
    return {
        "targets": entries,
        "dependencies": [
            {"sourceControl": [{"identity": package_name.lower()}]}
            for package_name in sorted(packages)
        ],
    }


def self_test_layers() -> int:
    """Exercise the layer check on graphs written out by hand.

    The risk mirrors the scanner's: a closure that stopped following an edge, or a rule that
    quietly matched nothing, would turn this into a check that always passes. So each case
    asserts a violation that MUST be found, as well as one that must not.
    """
    failures: list[str] = []

    def expect(condition: bool, what: str) -> None:
        if not condition:
            failures.append(what)

    # A transitive path is refused, and the path printed is the shortest one.
    package = synthetic_package({
        "Domain": ["Middle"], "Middle": ["Transport"], "Transport": [],
        "Other": ["Domain"],
    })
    rule = Layer("no-transport", frozenset({"Domain"}), reason="r",
                 forbid=frozenset({"Transport"}))
    violations, problems = check_layers(package, (rule,), {})
    expect(problems == [], f"clean table reported problems: {problems}")
    expect([v.path for v in violations] == [("Domain", "Middle", "Transport")],
           f"transitive path not found: {[v.path for v in violations]}")

    # `only` refuses everything else, an external package included, matched case-insensitively.
    package = synthetic_package({"Leaf": ["Helper", "GRDB.swift/GRDB"], "Helper": []})
    rule = Layer("leaf", frozenset({"Leaf"}), reason="r", only=frozenset({"Helper"}))
    violations, problems = check_layers(package, (rule,), {})
    expect(problems == [], f"only-rule reported problems: {problems}")
    expect([v.reached for v in violations] == ["package:grdb.swift"],
           f"only-rule missed the package: {[v.reached for v in violations]}")
    rule = Layer("leaf", frozenset({"Leaf"}), reason="r",
                 forbid=frozenset({"package:grdb.swift"}))
    violations, _ = check_layers(package, (rule,), {})
    expect(len(violations) == 1, "a forbidden package was not found")

    # `*` covers libraries and executables, never a test target, and honors its exemptions.
    package = synthetic_package({
        "Root": [], "App": ["Root"], "Library": ["Root"], "RootTests": ["Root"],
    }, tests={"RootTests"})
    rule = Layer("top", frozenset({EVERY_TARGET}), reason="r", forbid=frozenset({"Root"}),
                 except_sources=frozenset({"App"}))
    violations, problems = check_layers(package, (rule,), {})
    expect(problems == [], f"star rule reported problems: {problems}")
    expect([v.source for v in violations] == ["Library"],
           f"star rule sources wrong: {[v.source for v in violations]}")

    # A direct rule refuses a declared edge and ignores the same node two hops away.
    package = synthetic_package({"Tool": ["Domain"], "Domain": ["Reader"], "Reader": []})
    rule = Layer("direct", frozenset({"Tool"}), reason="r", forbid=frozenset({"Reader"}),
                 direct=True)
    violations, problems = check_layers(package, (rule,), {})
    expect(problems == [] and violations == [],
           f"a direct rule refused a transitive path: {[v.path for v in violations]}")
    package = synthetic_package({"Tool": ["Domain", "Reader"], "Domain": ["Reader"], "Reader": []})
    violations, _ = check_layers(package, (rule,), {})
    expect([v.path for v in violations] == [("Tool", "Reader")],
           f"a direct rule missed a declared edge: {[v.path for v in violations]}")

    # An exception silences exactly its path, and one the graph no longer needs is reported.
    package = synthetic_package({"A": ["B"], "B": []})
    rule = Layer("no-b", frozenset({"A"}), reason="r", forbid=frozenset({"B"}))
    violations, problems = check_layers(package, (rule,), {("no-b", "A", "B"): "why"})
    expect(violations == [] and problems == [], "an exception did not silence its path")
    package = synthetic_package({"A": [], "B": []})
    _, problems = check_layers(package, (rule,), {("no-b", "A", "B"): "why"})
    expect(any("no longer needed" in p for p in problems), "a stale exception was not reported")

    # A rule that names something the manifest lacks is a problem, not a silent pass.
    rule = Layer("renamed", frozenset({"Gone"}), reason="r", forbid=frozenset({"Missing"}))
    _, problems = check_layers(package, (rule,), {})
    expect(sum("does not have" in p for p in problems) == 2,
           f"unknown names were not reported: {problems}")
    rule = Layer("both", frozenset({"A"}), reason="r", forbid=frozenset({"B"}),
                 only=frozenset())
    _, problems = check_layers(package, (rule,), {})
    expect(any("exactly one" in p for p in problems), "a rule with both forms was accepted")

    # An SDK import a target refuses is found in its files, and a refusal of a module that
    # is not an SDK module, or of a target the manifest lacks, is a problem.
    import tempfile
    with tempfile.TemporaryDirectory() as directory:
        with open(os.path.join(directory, "View.swift"), "w") as handle:
            handle.write("import Foundation\nimport SwiftUI\n")
        package = {"targets": [{"name": "Core", "type": "regular", "path": directory,
                                "dependencies": []}]}
        found = refused_sdk_imports(package, {"Core": {"SwiftUI": "r"}})
        expect(len(found) == 1 and "imports SwiftUI" in found[0],
               f"a refused SDK import was not found: {found}")
        expect(refused_sdk_imports(package, {"Core": {"AppKit": "r"}}) == [],
               "an SDK import the target does not write was reported")
        found = refused_sdk_imports(package, {"Gone": {"SwiftUI": "r"}, "Core": {"GRDB": "r"}})
        expect(len(found) == 2, f"a stale refusal was not reported: {found}")
    for name, modules in SDK_IMPORTS_REFUSED.items():
        for module, reason in modules.items():
            expect(bool(reason.strip()), f"SDK refusal {name}/{module} has no reason")

    # The real table is well formed without a manifest: each rule says why, and each
    # exception points at a rule that exists.
    for layer in LAYERS:
        expect(bool(layer.reason.strip()), f"rule '{layer.name}' has no reason")
        expect((layer.only is None) != (not layer.forbid),
               f"rule '{layer.name}' needs exactly one of forbid and only")
    rules = {layer.name for layer in LAYERS}
    for key, reason in LAYER_EXCEPTIONS.items():
        expect(key[0] in rules, f"exception {key} names no rule")
        expect(bool(reason.strip()), f"exception {key} has no reason")

    if failures:
        print("FAIL: layer check")
        for failure in failures:
            print(f"  - {failure}")
        return 1
    print("Layer check self-test passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
