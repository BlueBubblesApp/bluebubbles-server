//  ManifestField
//  A service's own field as a typed handle, so reading one the manifest does not declare
//  does not compile.
//
//  A manifest field is stored as text whatever its kind, and a read keyed by a string is a read
//  a rename does not reach: the manifest's key changes, the read's does not, and the read
//  answers `""`, which is what "never configured" reads as. The service then refuses to start
//  for want of a token the person has entered. So a service names its own field by a KEY PATH
//  into its field set (`\ZrokFields.accountToken`): a field that is not declared there is not
//  a property, and the read is a compile error rather than an empty string.
//
//  Three things hold the handles to the manifest, and none of them is a scan of the source:
//
//    - **The field set is enumerated, not listed.** `ServiceFields.declared` reflects over the
//      set's stored properties, so `ManifestValidator` compares every handle with the form in
//      both directions at launch and in `BuiltInManifestTests`, and a handle added without a
//      form field (or a form field without a handle) is a refused manifest.
//    - **The type is checked against the kind.** A handle's `codec` says what the stored text
//      becomes; the validator refuses a `.flag` on a text field or an `.integer` on a toggle,
//      so the descriptor stays the one declaration of what control a field is.
//    - **The parse is here, once.** A service receives `Bool`, `Int?` or `String`, never the
//      stored text to parse at the read: two reads parsing one field differently were two
//      answers to whether it is configured. `ManifestFieldParseTests` pins every spelling.
//
//  The descriptor (label, help, kind, validation, default) stays in the manifest's form, built
//  from the handle's key path, so the key is spelled once and the form is still data a
//  third-party manifest could express.
//
//  There is no codec for a `date`, `decimal` or `multiSelect` field because no built-in
//  declares one; the manifest takes no speculative capability.

import BBCore
import Foundation

/// What a field's stored text becomes, as data the validator can hold to the field's kind.
package enum ManifestFieldCodec: Sendable, Equatable {
  /// The stored text, as stored; empty when the field was never written.
  case text
  /// `Bool(loose:)` of the stored text, or `whenUnreadable` for empty or unrecognized text.
  case flag(whenUnreadable: Bool)
  /// The integer the stored text is once spaces and tabs are trimmed, or nil.
  case integer

  /// Whether a field of `kind` stores text this codec reads.
  ///
  /// A toggle stores a loose Bool and a number an integer, so neither may be read as the
  /// other. A select whose every option is an integer may be read as one: Tailscale's HTTPS
  /// port is picked from a list and acted on as a number.
  package func accepts(_ kind: FieldKind) -> Bool {
    switch (self, kind) {
    case (.flag, .toggle): true
    case (.flag, _): false
    case (.integer, .number): true
    case (.integer, .select(let options)):
      !options.isEmpty && options.allSatisfy { Int($0.value) != nil }
    case (.integer, _): false
    case (.text, .toggle), (.text, .number), (.text, .decimal): false
    case (.text, _): true
    }
  }
}

/// A field a manifest declares, erased, for the validator and the scope.
package protocol AnyManifestField: Sendable {
  /// Relative to the service's namespace; see `ServiceManifest.storageKey(for:)`.
  var key: String { get }
  var codec: ManifestFieldCodec { get }
}

/// One of a service's own fields, and the type it reads as.
///
/// Built by `text(_:)`, `flag(_:whenUnreadable:)` or `integer(_:)`, so the codec and the value
/// type cannot disagree.
package struct ManifestField<Value: Sendable>: AnyManifestField {
  package let key: String
  package let codec: ManifestFieldCodec
  private let decodeStored: @Sendable (String) -> Value
  private let encodeValue: @Sendable (Value) -> String

  private init(
    key: String, codec: ManifestFieldCodec,
    decode: @escaping @Sendable (String) -> Value,
    encode: @escaping @Sendable (Value) -> String
  ) {
    self.key = key
    self.codec = codec
    self.decodeStored = decode
    self.encodeValue = encode
  }

  /// What `stored` means; `""` is a field never written.
  package func decode(_ stored: String) -> Value { decodeStored(stored) }

  package func encode(_ value: Value) -> String { encodeValue(value) }
}

extension ManifestField where Value == String {
  /// Text, a paragraph, a URL, a path, a select or an event subscription, read as stored.
  package static func text(_ key: String) -> Self {
    Self(key: key, codec: .text, decode: { $0 }, encode: { $0 })
  }
}

extension ManifestField where Value == Bool {
  /// A toggle, read as every boolean is (`Bool(loose:)`).
  ///
  /// - Parameter whenUnreadable: the answer for a field that is empty or holds text that is
  ///   not a boolean. False for every toggle but one whose quieter answer is the unsafe one:
  ///   the MCP send notification is on until it is switched off.
  package static func flag(_ key: String, whenUnreadable: Bool = false) -> Self {
    Self(
      key: key, codec: .flag(whenUnreadable: whenUnreadable),
      decode: { Bool(loose: $0) ?? whenUnreadable }, encode: { $0 ? "true" : "false" })
  }
}

extension ManifestField where Value == Int? {
  /// A number, or a select of integers: nil for a field that is empty or not an integer, so
  /// the service decides what an unset one means.
  package static func integer(_ key: String) -> Self {
    Self(
      key: key, codec: .integer,
      decode: { Int($0.trimmingCharacters(in: .whitespaces)) },
      encode: { $0.map(String.init) ?? "" })
  }
}

/// The handles for one manifest's fields: a struct whose stored `let`s are `ManifestField`s.
///
/// A struct rather than an enum because each field has its own value type, which an enum case
/// cannot carry. Stored properties rather than statics because a key path needs an instance
/// root and because `Mirror` can enumerate them: `declared` is the whole list with nothing
/// written beside it. A computed property is invisible to it, so a handle must be a `let`.
package protocol ServiceFields: Sendable {
  init()
}

extension ServiceFields {
  /// Every handle this set declares, in declaration order.
  package static var declared: [any AnyManifestField] {
    Mirror(reflecting: Self()).children.compactMap { $0.value as? any AnyManifestField }
  }

  package static func handle<Value>(
    _ field: KeyPath<Self, ManifestField<Value>>
  ) -> ManifestField<Value> {
    Self()[keyPath: field]
  }
}

extension FieldDescriptor {
  /// A descriptor keyed by its handle, so the key is spelled once, in the field set.
  package init<Fields: ServiceFields, Value>(
    _ field: KeyPath<Fields, ManifestField<Value>>,
    label: String,
    help: String? = nil,
    kind: FieldKind,
    isSecret: Bool = false,
    isConfidential: Bool = false,
    isRequired: Bool = false,
    visibleWhen: FieldCondition? = nil,
    disabledWhen: FieldCondition? = nil,
    disabledReason: String? = nil,
    validation: FieldValidation? = nil
  ) {
    self.init(
      key: Fields.handle(field).key, label: label, help: help, kind: kind, isSecret: isSecret,
      isConfidential: isConfidential, isRequired: isRequired, visibleWhen: visibleWhen,
      disabledWhen: disabledWhen, disabledReason: disabledReason, validation: validation)
  }
}

extension FieldCondition {
  /// A condition on a sibling field, named by its handle.
  package init<Fields: ServiceFields, Value>(
    _ field: KeyPath<Fields, ManifestField<Value>>, equals: String, orEquals: [String] = []
  ) {
    self.init(field: Fields.handle(field).key, equals: equals, orEquals: orEquals)
  }
}

extension ServiceManifest {
  /// The storage key of one of this manifest's own fields, named by its handle.
  ///
  /// For the code outside a service that has to name the key itself: the composition root
  /// adopting old settings, the app's MCP rows, a test writing a value in.
  package func storageKey<Fields: ServiceFields, Value>(
    for field: KeyPath<Fields, ManifestField<Value>>
  ) -> String {
    assert(declaresFields(Fields.self), "\(id) does not declare \(Fields.self)")
    return storageKey(for: Fields.handle(field).key)
  }

  /// Whether `fields` is the field set this manifest's form was built from.
  package func declaresFields(_ fields: any ServiceFields.Type) -> Bool {
    fieldSet.map { ObjectIdentifier($0) == ObjectIdentifier(fields) } ?? false
  }
}
