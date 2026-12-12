//  RequestMapperSources
//  The request mappers a handler calls, read with the handler by the parameter-parity scans.
//
//  A v1 or v2 body becomes a typed request beside the type it becomes, in a
//  `Sources/BBInterfaces/<Type>+V1.swift` file (`MessageSender.SendTextRequest.init(v1:)`),
//  so a handler that hands its body to a mapper does not name the fields the mapper reads.
//  `RequestParameterParityTests` and `V2ParameterParityTests` scope their scan to the file
//  that registers a route; this widens that scope by exactly the mapper files the handler
//  calls into, and no further: a mapper file is added only when the handler both calls a
//  `v1:` mapper and names one of the types that file extends.

import BBTestCore
import Foundation

enum RequestMapperSources {

  /// Each mapper file's code, comments removed, with the top-level types it extends.
  static let mappers: [(types: Set<String>, code: String)] = {
    let files = try! SourceScanner.swiftFiles(under: "Sources/BBInterfaces")
      .filter { $0.path.hasSuffix("+V1.swift") }
    precondition(files.count >= 3, "found \(files.count) request mapper files")
    return files.map { file in
      let code = file.code
      let types = code.matches(of: /(?m)^extension ([A-Za-z_][A-Za-z0-9_]*)/).map {
        String($0.1)
      }
      return (Set(types), code)
    }
  }()

  /// Every BBInterfaces file's code, comments removed: where a declared field is read when a
  /// parser one layer down takes the body apart. `DeclaredInputReads` scopes it to the files
  /// that name the route's input type.
  static let interfaceFiles: [String] = {
    try! SourceScanner.swiftFiles(under: "Sources/BBInterfaces").map(\.code)
  }()

  /// `handlerCode`, followed by the code of every mapper file it calls into.
  static func withMappers(_ handlerCode: String) -> String {
    guard handlerCode.contains("v1:") else { return handlerCode }
    var text = handlerCode
    for mapper in mappers where mapper.types.contains(where: { handlerCode.contains("\($0).") }) {
      text += "\n" + mapper.code
    }
    return text
  }
}
