//  BannedPatterns
//  Runs SwiftLint over `Sources/` and `Helper/` once per build, so a banned pattern fails
//  `swift build` and shows in the editor.
//
//  ONE INVOCATION FOR THE WHOLE TREE, from one target. SwiftLint's own build-tool plugin lints
//  the target it is attached to, so covering every module means attaching it to every module:
//  sixty-odd SwiftLint processes before each build, measured at about eight seconds on a build
//  that has nothing to compile. This plugin is attached to `BBCore` alone, which every server
//  and app product builds, and lints what `.swiftlint.yml` includes: one process, with
//  SwiftLint's cache in this plugin's work directory, so a build that changed nothing re-reads
//  nothing.
//
//  A prebuild command, because SwiftPM runs one on every build: a build command runs only when
//  something consumes its outputs, and a lint produces nothing to consume. Prebuild commands
//  may only run a prebuilt binary, which is the point of taking SwiftLint as the release
//  artifact `SwiftLintPlugins` vends (`SwiftLintBinary`) rather than building it from source.
//
//  The files are not passed on the command line. SwiftLint reads the tree from the
//  configuration's `included` list, relative to `BUILD_WORKSPACE_DIRECTORY`, so a failure
//  prints the violations rather than a command line listing every file in the package.
//
//  The injected helper's targets do not link `BBCore`, so its arm64e build does not run this.
//  Its sources are linted all the same, by every build that does.

import Foundation
import PackagePlugin

@main
struct BannedPatterns: BuildToolPlugin {
  func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
    let root = context.package.directoryURL
    let cache = context.pluginWorkDirectoryURL.appending(path: "Cache")
    let output = context.pluginWorkDirectoryURL.appending(path: "Output")
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    return [
      .prebuildCommand(
        displayName: "Checking banned patterns with SwiftLint",
        executable: try context.tool(named: "swiftlint").url,
        arguments: [
          "lint", "--quiet",
          "--config", root.appending(path: ".swiftlint.yml").path(percentEncoded: false),
          "--cache-path", cache.path(percentEncoded: false),
        ],
        environment: ["BUILD_WORKSPACE_DIRECTORY": root.path(percentEncoded: false)],
        outputFilesDirectory: output)
    ]
  }
}
