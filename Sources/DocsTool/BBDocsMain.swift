//  bb-docs
//  Rewrites, or checks, the generated sections of the documentation.
//
//  A reference table that lists what the code declares is rendered from the declarations,
//  between markers in the Markdown; `Sources/BBDocs/GeneratedSections.swift` says how. This
//  is the command that runs it, from the repository root:
//
//    swift run bb-docs emit     # rewrite every generated section in place
//    swift run bb-docs check    # exit 1, naming each stale section, if one differs
//    swift run bb-docs list     # every section and the document that places it
//
//  `check` is also what `GeneratedDocsTests` runs inside `swift test`. Output goes to standard
//  output through `FileHandle`, because the banned-patterns lint refuses `print(` outside the
//  executables its configuration names.

import ArgumentParser
import BBDocs
import Foundation

@main
struct BBDocsCommand: ParsableCommand {

  static let configuration = CommandConfiguration(
    commandName: "bb-docs",
    abstract: "Render the generated sections of the documentation from the declarations.",
    subcommands: [Emit.self, Check.self, List.self],
    defaultSubcommand: Check.self
  )
}

/// The checkout: the working directory, which has to hold `Package.swift`.
private func repositoryRoot() throws -> URL {
  let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
  guard FileManager.default.fileExists(atPath: root.appendingPathComponent("Package.swift").path)
  else {
    write("Run bb-docs from the repository root, the directory that holds Package.swift.")
    throw ExitCode.failure
  }
  return root
}

private func write(_ line: String) {
  FileHandle.standardOutput.write(Data((line + "\n").utf8))
}

/// Runs `body`, turning a refusal from the generator into its sentence and a failing exit.
private func reporting<T>(_ body: () throws -> T) throws -> T {
  do {
    return try body()
  } catch let error as DocsError {
    write(error.description)
    throw ExitCode.failure
  }
}

struct Emit: ParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Rewrite every generated section from the declarations it describes.")

  func run() throws {
    let root = try repositoryRoot()
    let rewritten = try reporting { try DocsGenerator.emit(root: root) }
    if rewritten.isEmpty {
      write("Every generated section is up to date.")
    } else {
      write("Rewrote \(rewritten.map(\.description).joined(separator: ", ")).")
    }
  }
}

struct Check: ParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Exit non-zero if a generated section differs from what its declarations render.")

  func run() throws {
    let root = try repositoryRoot()
    let stale = try reporting { try DocsGenerator.stale(root: root) }
    guard stale.isEmpty else {
      write(DocsGenerator.failureMessage(stale))
      throw ExitCode.failure
    }
    write("Every generated section is up to date.")
  }
}

struct List: ParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "List every generated section and the document that places it.")

  func run() throws {
    let root = try repositoryRoot()
    let documents = try reporting { try DocsGenerator.render(root: root) }
    for document in documents {
      for id in SectionMarkers.ids(in: document.committed) {
        write("\(id)\t\(document.file)")
      }
    }
  }
}
