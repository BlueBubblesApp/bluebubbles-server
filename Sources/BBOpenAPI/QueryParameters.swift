//  QueryParameters
//  The query string, per handler.
//
//  GENERATED from each route's `RouteInput`: a `.query` field is read by the handler through
//  the same declaration the document describes, so the two cannot disagree.
//
//  Inference could not fill this in. The recorder hashes query KEYS into a fixture's filename
//  and does not store them per operation, so a corpus proves a parameter was used once, not
//  what it means or what it accepts. What each declaration says comes from the handler, for
//  which parameters exist, and from the reference, for the semantics the v1 surface is frozen
//  against.
//
//  Keyed by `HandlerID` rather than operation, because routes that share a handler share its
//  input: four participant routes share two.
//
//  See docs/api/README.md § Query parameters.

import BBHTTPAPI
import BBRouteContract

package enum QueryParameters {

  package struct Parameter: Sendable {
    package let name: String
    package let type: String
    package let description: String
    /// Present for a parameter whose accepted values are a closed set.
    package let allowed: [String]?
    /// What the server uses when the parameter is absent.
    package let defaultValue: String?

    /// A declared query field, as the document describes it.
    init(field: InputDescriptor) {
      self.name = field.name
      self.type = field.schema.typeName ?? "string"
      self.description = field.description
      self.allowed = field.allowed
      self.defaultValue = field.defaultValue
    }
  }

  /// Every route's query parameters, from the `.query` fields its input declares.
  package static let byHandler: [HandlerID: [Parameter]] = {
    var derived: [HandlerID: [Parameter]] = [:]
    for entry in RouteCatalog.routes where derived[entry.route.handlerID] == nil {
      guard let input = entry.route.input else { continue }
      let fields = input.fields(in: .query)
      guard !fields.isEmpty else { continue }
      derived[entry.route.handlerID] = fields.map(Parameter.init(field:))
    }
    return derived
  }()
}
