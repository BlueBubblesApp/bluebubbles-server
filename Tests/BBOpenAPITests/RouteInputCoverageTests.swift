//  RouteInputCoverageTests
//  Every route that reads a request declares what it reads, and nothing describes a request
//  any other way.
//
//  A route whose input is declared (`RouteDefinition.input`) is validated, documented and
//  parity-checked from that one declaration. The hand-written tables it replaced (rule sets,
//  JSON bodies, multipart forms and raw bodies keyed by handler) were joined to the route by
//  nothing but the handler id: the shape a field could be described four times in and
//  disagree with itself, and twice did (`tempGuid` and `method` documented as required on a
//  form whose rules require neither). Those tables are gone; the derived views of the same
//  names (`ValidationRules.table`, `RequestBodies.byHandler`, `MultipartBodies.byHandler`,
//  `RawBodies.byHandler`) are read off the route table. What is left to hold is that no route
//  slips back to having a request and no declaration.
//
//  See `.claude/docs/api.md` § Route inputs.

import BBHTTPAPI
import BBOpenAPI
import BBRouteContract
import Testing

@Suite("Route input coverage")
struct RouteInputCoverageTests {

  @Test("Every write route declares its input")
  func everyWriteRouteIsDeclared() {
    // A write route is the one that can carry a body, and its body is documented, validated
    // and read from its declaration and from nowhere else.
    for entry in RouteCatalog.routes where entry.route.method != .get {
      #expect(
        entry.route.input != nil,
        "\(entry.route.method.rawValue) \(entry.path) has no RouteInput")
    }
  }

  @Test("Every route that receives a file declares the form it receives")
  func everyFileRouteDeclaresItsForm() {
    // `body: .file` is how the router knows to stream the upload to disk; `.form` is how the
    // document knows the parts. A route with one and not the other is documented as a JSON
    // body it never reads, or receives a form the document does not describe.
    for entry in RouteCatalog.routes where entry.route.body == .file {
      guard case .form? = entry.route.input?.body else {
        Issue.record("\(entry.route.handlerID.rawValue) receives a file and declares no form")
        continue
      }
    }
  }

  @Test("A form's text parts are the route's declared fields, with the rules' required set")
  func formTextPartsAreDeclared() {
    for (handler, form) in MultipartBodies.byHandler {
      guard
        let input = RouteCatalog.routes.first(where: { $0.route.handlerID == handler })?
          .route.input
      else { continue }
      let text = form.fields.filter { $0.kind == "string" }
      #expect(text.map(\.name) == input.fields(in: .body).map(\.name), "\(handler.rawValue)")
      for part in text {
        let rules = input.validation?.fields.first { $0.field == part.name }?.rules ?? []
        let ruled = rules.contains { $0 == .required || $0 == .present }
        let declared = input.fields(in: .body).first { $0.name == part.name }?.isRequired ?? false
        #expect(part.isRequired == (ruled || declared), "\(handler.rawValue).\(part.name)")
      }
    }
  }

  @Test("The attachment form requires what the reference requires and nothing more")
  func attachmentFormRequiredSet() {
    // The case that a hand-written form had wrong: `tempGuid` and `method` were documented
    // as required on `POST message/attachment`, and the reference requires neither.
    guard let form = MultipartBodies.byHandler[.messageSendAttachment] else {
      Issue.record("message/attachment declares no form")
      return
    }
    let required = Set(form.fields.filter(\.isRequired).map(\.name))
    #expect(required == ["attachment", "chatGuid", "name"])
  }
}
