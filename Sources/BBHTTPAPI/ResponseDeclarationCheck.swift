//  ResponseDeclarationCheck
//  A route that declares what it answers with answers with that and nothing else.
//
//  The document's description of such a route is generated from the declaration: the schema
//  from the declared `ResponseShape`, the media type from `.bytes`, the status from
//  `.noContent`. A handler answering with a different type, a hand-built `.data` tree, the
//  envelope where bytes were declared or bytes where the envelope was, would make the
//  document wrong again in exactly the way the declaration exists to prevent. Checked on
//  every request in a DEBUG build, where every suite that drives the route sees it as a 500
//  naming both; compiled out of a release build, where the answer is sent as the handler built
//  it.
//
//  A `.list` is held row by row: its rows reach here as shapes (`RouteResult.encodedList`),
//  so a row of another type is refused like a single answer of another type. The three
//  declarations with no shape are held to what they promise: `.empty` to no `data`, `.entity`
//  to one row and `.entityList` to an array of them, as the shared serializer builds them.

import BBCore
import BBRouteContract
import Foundation

enum ResponseDeclarationCheck {

  /// The handler answered with something other than what its route declares.
  struct Mismatch: HTTPError {
    let status = 500
    let errorType = ErrorType.serverError
    let responseMessage = ResponseMessage.serverError.rawValue
    let errorMessage: String
  }

  static func check(_ result: RouteResult, against route: RouteDefinition) throws {
    // In every build, and for a route that declares nothing: `.raw` is the one result that
    // does not send the envelope, so it is refused wherever it was not declared.
    if case .raw = result, !(route.response?.isJSONRPC ?? false) {
      throw Mismatch(
        errorMessage: "\(route.handlerID.rawValue) answered outside the envelope without "
          + "declaring it")
    }
    guard BuildFlavor.isDevelopment, let declaration = route.response else { return }
    if let refusal = mismatch(result, declaration, route.handlerID) {
      throw Mismatch(errorMessage: refusal)
    }
  }

  /// Why `result` is not what `declaration` promises, or nil when it is.
  static func mismatch(
    _ result: RouteResult, _ declaration: ResponseDeclaration, _ handler: HandlerID
  ) -> String? {
    switch (declaration, result) {
    case (_, .cached(let inner, _)):
      return mismatch(inner, declaration, handler)
    case (_, .notModified):
      return nil
    case (.list(let declared, _), .encodedList(let rows, _)):
      guard let stray = rows.first(where: { type(of: $0) != declared }) else { return nil }
      return "\(handler.rawValue) declares rows of \(declared) and answered \(type(of: stray))"
    case (.list(let declared, _), _):
      return "\(handler.rawValue) declares rows of \(declared) and answered something else"
    case (.empty, .data(nil, _, _)):
      return nil
    case (.empty, _):
      return "\(handler.rawValue) declares no data and answered with some"
    case (.entity, .data(.object?, _, _)), (.entityList, .data(.array?, _, _)):
      return nil
    case (.entity(let entity, _), _):
      return "\(handler.rawValue) declares one \(entity.rawValue) row and answered otherwise"
    case (.entityList(let entity, _), _):
      return "\(handler.rawValue) declares \(entity.rawValue) rows and answered otherwise"
    case (.object, .encoded(let shape, _)), (.oneOf, .encoded(let shape, _)):
      let declared = declaration.shapes
      if declared.contains(where: { $0 == type(of: shape) }) { return nil }
      return "\(handler.rawValue) declares \(declared) and answered \(type(of: shape))"
    case (.object, _), (.oneOf, _):
      return "\(handler.rawValue) declares \(declaration.shapes) and answered a hand-built value"
    case (.bytes, .bytes), (.bytes, .file):
      return nil
    case (.bytes, _):
      return "\(handler.rawValue) declares a body of bytes and answered with the envelope"
    case (.noContent, .noData):
      return nil
    case (.noContent, _):
      return "\(handler.rawValue) declares no content and answered with a body"
    case (.jsonRPC, .raw):
      return nil
    case (.jsonRPC, _):
      return "\(handler.rawValue) declares a JSON-RPC answer and answered with the envelope"
    }
  }
}
