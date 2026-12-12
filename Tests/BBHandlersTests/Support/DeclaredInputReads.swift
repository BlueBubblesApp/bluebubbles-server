//  DeclaredInputReads
//  Whether every field a route declares is read, by its Swift name, where the route is served.
//
//  A route with a `RouteInput` declares each field once, as a `static let` on an enum named
//  for the route (`GenmojiCreateInput.count`), and the handler or the request mapper reads it
//  through that name. So the parity suites ask the question of the declaration rather than
//  of a string literal ("does the handler file say `"count"`?"): does the
//  code that serves the route name `GenmojiCreateInput.count`? The name is per route, so a
//  coincidence in another route's code cannot answer for it.
//
//  The scope is the file that registers the route's handler, the request mappers it calls
//  (`RequestMapperSources`), and any file in BBInterfaces that names the input type: a mapper
//  that takes the body apart (`MessageReader.Query.parse`) is where those fields are read.

import BBHTTPAPI
import BBRouteContract
import Foundation

enum DeclaredInputReads {

  /// The fields of `input` that nothing in `handlerCode` or the interfaces that name the
  /// input reads, as `Owner.name`. A field declared `inert(_:)` is not asked for: its reason
  /// is the decision, written beside the field.
  static func unread(_ input: RouteInput, handlerCode: String) -> [String] {
    let owner = input.owner
    let scope =
      handlerCode + "\n"
      + RequestMapperSources.interfaceFiles.filter { $0.contains("\(owner).") }.joined(
        separator: "\n")
    return input.entries.filter { $0.isReadable && $0.inertReason == nil }.map {
      "\(owner).\($0.name)"
    }
    .filter { !scope.contains($0) && !scope.contains(backticked($0)) }
  }

  private static func backticked(_ reference: String) -> String {
    guard let dot = reference.lastIndex(of: ".") else { return reference }
    return reference[..<dot] + ".`" + reference[reference.index(after: dot)...] + "`"
  }
}
