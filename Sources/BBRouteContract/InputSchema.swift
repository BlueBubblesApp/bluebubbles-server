//  InputSchema
//  The documented shape of one request field, and a field described with it.
//
//  Deliberately small: these are request and response bodies, not a type system. Used by an
//  `InputField` to say what a body field looks like in the generated document, by a
//  `ResponseShape`'s encoder for the schema it reads off a type.

/// A property's shape. Deliberately small: these are request bodies, not a type system.
package indirect enum InputSchema: Sendable {
  case string
  case integer
  case number
  case boolean
  /// Unknown: no example shows a value, so nothing says what the field holds.
  case anything
  /// Free-form ON PURPOSE: any JSON at all, because the value is somebody else's document
  /// passed through whole (an iMessage app's own payload). Documented as such rather than
  /// left `anything`, which reads as a field nobody described.
  case freeForm
  case array(of: InputSchema)
  case object(properties: [InputProperty])
  /// An object whose KEYS are data (a feature flag's id, a diagnostic's name) and whose
  /// values all have one shape: `additionalProperties` in the document.
  case map(of: InputSchema)

  package var typeName: String? {
    switch self {
    case .string: "string"
    case .integer: "integer"
    case .number: "number"
    case .boolean: "boolean"
    case .array: "array"
    case .object, .map: "object"
    case .anything, .freeForm: nil
    }
  }
}

package struct InputProperty: Sendable {
  package let name: String
  package let schema: InputSchema
  package let description: String
  package let isRequired: Bool

  package init(
    _ name: String, _ schema: InputSchema, _ description: String, required: Bool = false
  ) {
    self.name = name
    self.schema = schema
    self.description = description
    self.isRequired = required
  }
}
