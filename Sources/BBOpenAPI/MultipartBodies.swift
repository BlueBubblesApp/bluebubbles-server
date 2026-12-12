//  MultipartBodies
//  The routes that take a file upload, as the document describes their forms.
//
//  READ OFF THE ROUTE TABLE, not written here. A form route declares its body as
//  `BodyDocumentation.form` on its `RouteInput`: the summary, the file parts and a sample of
//  the text parts there, and the text parts themselves are the route's `.body` fields. So a
//  text part is documented from the declaration the handler reads it through, and whether it
//  is required is decided by the reference's rules where it validates, exactly as on a JSON
//  body: a form documented by hand had already marked `tempGuid` and `method` required on
//  `POST message/attachment`, which the reference requires neither of.
//
//  Inference cannot help here: the recorder stores a multipart body as `kind: "text"` (the
//  raw `Content-Disposition` blob), so it sees a string where the other routes give it JSON.
//
//  See docs/api/README.md § Multipart uploads.

import BBHTTPAPI
import BBRouteContract

package enum MultipartBodies {

  /// One route's form: what it is for, its parts, and a sample of the text ones.
  package struct Form: Sendable {
    package let summary: String
    /// The file parts first, then the text parts in the route's declared order.
    package let fields: [Field]
    /// The non-file parts a real request carries, or nil where the file is the whole form.
    package let example: OrderedJSON?
  }

  package struct Field: Sendable {
    package let name: String
    /// `string` or `binary`. Binary renders as a file picker in a viewer.
    package let kind: String
    package let description: String
    package let isRequired: Bool
  }

  /// Every documented form, keyed by handler, from each route's input.
  package static let byHandler: [HandlerID: Form] = RequestBodies.declared { input in
    guard case .form(let form) = input.body else { return nil }
    let files = form.files.map {
      Field(name: $0.name, kind: "binary", description: $0.description, isRequired: $0.isRequired)
    }
    // Every text part is a string on the wire, whatever its field reads it as.
    let text = input.fields(in: .body).map { field in
      Field(
        name: field.name, kind: "string", description: field.description,
        isRequired: field.isRequired
          || field.rules.contains { $0 == .required || $0 == .present })
    }
    return Form(summary: form.summary, fields: files + text, example: form.example)
  }
}
