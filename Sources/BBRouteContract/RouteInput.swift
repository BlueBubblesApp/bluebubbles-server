//  RouteInput
//  Everything a route reads from its request, in one value: its fields, the part of the
//  request the reference's validator reads, and what the document says about the body.
//
//  A route carries its input in the route table (`RouteDefinition.input`), and everything
//  that would otherwise be a separate table keyed by handler is read off it: the v1 rule set
//  (`ValidationRules.ruleSet(for:)`), the query parameters and the request body the document
//  emits (`QueryParameters`, `RequestBodies`), and the names the parameter-parity suites hold
//  the reference and the handlers to. One route is one edit.
//
//  DECLARED AS A TYPE, ONE PER ROUTE (or per handler, where routes share one): an enum named
//  `<Handler>Input` with each field a `static let` under its wire name, and `input` listing
//  them. The handler, or the mapper in BBInterfaces, reads `GenmojiCreateInput.count`, which
//  is how `V2ParameterParityTests` and `RequestParameterParityTests` find that a declared
//  field is read without asking for a string literal at the call site.
//
//  ORDER IS THE CONTRACT where the reference validates: only the first failure is reported,
//  fields in the reference's order and each field's rules in order, so `entries` is
//  transcribed in that order and not sorted. The document lists fields in the same order.

import BBCore
import Foundation

package struct RouteInput: Sendable {
  /// The declaring type's name, which is how a reader of the source finds where each field
  /// is read: `GenmojiCreateInput.count`.
  package let owner: String
  /// Every field and rule, in declaration order.
  package let entries: [InputDescriptor]
  /// The part of the request the reference's v1 validator reads, or nil where the
  /// reference validates nothing on this route. Nil is not the same as an empty rule set,
  /// and `ValidationRuleParityTests` tells the two apart.
  package let validates: ValidationSource?
  package let body: BodyDocumentation

  package init(
    _ owner: Any.Type,
    validates: ValidationSource? = nil,
    body: BodyDocumentation = .unstated,
    _ entries: [any RouteInputEntry]
  ) {
    self.owner = String(describing: owner)
    self.entries = entries.map(\.descriptor)
    self.validates = validates
    self.body = body
  }

  /// The reference's rule set for this route, derived from the fields' rules in order.
  package var validation: ValidationRuleSet? {
    guard let validates else { return nil }
    return ValidationRuleSet(
      validates,
      entries.filter { !$0.rules.isEmpty }.map { FieldValidation($0.name, $0.rules) })
  }

  /// The fields that arrive in `location` and are documented there, in order.
  package func fields(in location: InputLocation) -> [InputDescriptor] {
    entries.filter { $0.location == location && $0.isReadable }
  }
}

/// What the document says about a route's request body.
///
/// Every write route says SOMETHING: "this route has no documented input" and "nobody
/// documented this route" are indistinguishable otherwise, and `RequestBodyTests` fails the
/// build on a write route that is in neither state.
package enum BodyDocumentation: Sendable {
  /// Nothing to say: a read, or a route documented by a recorded fixture alone.
  case unstated
  /// A JSON body, whose properties are the route's body fields.
  case json(JSONBodyDocumentation)
  /// No body, and why. The sentence is emitted as "Takes no request body. …", so it says
  /// what the route does with what it already has (the path, a query parameter).
  case none(String)
  /// A `multipart/form-data` upload: its file parts, and its text parts, which are the
  /// route's `.body` fields.
  case form(FormDocumentation)
  /// The body IS a file's bytes: no JSON, no form. Also a body in another protocol's own
  /// format, which this API passes on without reading its fields: its media type is JSON and
  /// its members are not declared here.
  case raw(RawBodyDocumentation)
}

/// A file upload's prose, its file parts and a sample of its text parts.
///
/// The text parts are not here: they are the route's `.body` fields, documented and validated
/// from the same declaration the handler reads them through, so a part cannot be documented
/// as required that the rules leave optional. What only this says is the FILE parts, which no
/// field reads: the upload layer writes each to disk before the handler runs.
///
/// Every part of a form is a STRING on the wire — multipart has no other type — so a text
/// part is documented as a string whatever its field reads it as, and the sample says `"0"`
/// rather than `0`, which is the detail a client author gets wrong first. The sample leaves
/// the file out deliberately: a viewer renders a `format: binary` part as a file picker, and
/// a placeholder string beside it would read as a value the server accepts.
package struct FormDocumentation: Sendable {
  package let summary: String
  package let files: [FilePart]
  /// The text parts a real request carries, or nil where the file is the whole form.
  package let example: OrderedJSON?

  package init(_ summary: String, files: [FilePart], example: OrderedJSON? = nil) {
    self.summary = summary
    self.files = files
    self.example = example
  }
}

/// One file part of a form.
package struct FilePart: Sendable {
  /// The part's name, which is the key the upload layer files it under.
  package let name: String
  package let description: String
  package let isRequired: Bool

  package init(_ name: String, _ description: String, required: Bool = true) {
    self.name = name
    self.description = description
    self.isRequired = required
  }
}

/// A body that is a file's own bytes.
///
/// Neither JSON nor a form, and documented as neither. Described as JSON, a generated client
/// would wrap an image in an object the server reads as bytes; described as a form, it would
/// add a boundary and a part header the server stores as part of the picture. Either way the
/// digest the server answers with would not be the digest of the client's file.
package struct RawBodyDocumentation: Sendable {
  package let summary: String
  /// What the document names as the body's media type. The server reads the type from the
  /// bytes, so this guides a client and decides nothing.
  package let contentType: String

  package init(_ summary: String, contentType: String) {
    self.summary = summary
    self.contentType = contentType
  }
}

/// A JSON body's prose and samples. Its properties are not here: they are the route's
/// `.body` fields.
package struct JSONBodyDocumentation: Sendable {
  package let summary: String
  /// What a caller can copy and send. Never empty. One is emitted as the media type's
  /// `example`, several as its `examples` map: the two are mutually exclusive in OpenAPI.
  package let examples: [BodyExample]
  /// False where every field is optional, so the route works with no body at all.
  package let isRequired: Bool
  /// True where the body is an ARRAY of the object the fields describe: the three contact
  /// write routes, whose bodies are lists of entries.
  package let isBatch: Bool

  package init(
    summary: String, example: OrderedJSON, required: Bool = true, batch: Bool = false
  ) {
    self.init(
      summary: summary, examples: [BodyExample("default", summary, nil, example)],
      required: required, batch: batch)
  }

  package init(
    summary: String, examples: [BodyExample], required: Bool = true, batch: Bool = false
  ) {
    self.summary = summary
    self.examples = examples
    self.isRequired = required
    self.isBatch = batch
  }
}

extension BodyDocumentation {
  /// A JSON body with one sample.
  package static func json(
    _ summary: String, example: OrderedJSON, required: Bool = true, batch: Bool = false
  ) -> Self {
    .json(
      JSONBodyDocumentation(summary: summary, example: example, required: required, batch: batch))
  }
}

/// One named sample, for a body whose useful requests are not all the same shape.
///
/// Most routes take one kind of request and one example says everything: a send is a send.
/// `POST /message/query` is the counter-case, because its `where` is an allowlist of eight
/// statements serving four unrelated jobs — an incremental sync, a search, a notification
/// hydration, a page of one conversation — and a single example can only show one of them.
package struct BodyExample: Sendable {
  /// The key in the OpenAPI `examples` map. Kebab-case.
  package let name: String
  /// The picker's LABEL, so it is short enough to be one: what this request asks for.
  ///
  /// A viewer renders this collapsed, on one line, in a box it shares with a button, and
  /// truncates what does not fit — measured at 335px against 480px of text, which cut the
  /// search sample off after "with reactio…". The reasoning goes in `description` and this
  /// stays under `maximumSummaryLength`.
  package let summary: String
  /// Why a client sends this one, for a reader of the document rather than of the picker.
  ///
  /// Scalar renders the summary and NOTHING else: measured against the bundled 1.67.0 by
  /// opening the picker and selecting through it, the collapsed label and each row carry
  /// the summary alone. Do not move anything a Scalar reader must see into it.
  package let description: String?
  package let value: OrderedJSON

  /// The longest a summary may be. Measured, not chosen: see `summary`.
  package static let maximumSummaryLength = 48

  package init(
    _ name: String, _ summary: String, _ description: String? = nil, _ value: OrderedJSON
  ) {
    self.name = name
    self.summary = summary
    self.description = description
    self.value = value
  }
}
