//  ManifestFieldTests
//  A field set held to its manifest's form, and each handle's type held to its field's kind.
//
//  The compiler refuses a key path to a field a set does not declare; these are the checks
//  that make "declared in the set" mean "declared in the form". The parse of each stored
//  spelling is pinned through the real store in `ManifestFieldParseTests`.

import BBServiceKit
import Foundation
import Testing

@Suite("Manifest fields")
struct ManifestFieldTests {

  struct ExampleFields: ServiceFields {
    let name: ManifestField<String> = .text("name")
    let enabled: ManifestField<Bool> = .flag("enabled")
    let port: ManifestField<Int?> = .integer("port")
  }

  static func manifest(
    fields: (any ServiceFields.Type)? = ExampleFields.self,
    settings: [FormElement],
    isBuiltIn: Bool = true
  ) -> ServiceManifest {
    ServiceManifest(
      id: ServiceIdentifier("app.example.fields"), name: "Example", summary: "Example.",
      category: .integration, fields: fields, settings: settings, isBuiltIn: isBuiltIn)
  }

  static let matchingForm: [FormElement] = [
    .header("Example"),
    .field(FieldDescriptor(\ExampleFields.name, label: "Name", kind: .text())),
    .field(FieldDescriptor(\ExampleFields.enabled, label: "Enabled", kind: .toggle())),
    .field(FieldDescriptor(\ExampleFields.port, label: "Port", kind: .number(range: 1...9))),
  ]

  @Test("The set is every stored handle, in declaration order")
  func declaredIsEnumerated() {
    #expect(ExampleFields.declared.map(\.key) == ["name", "enabled", "port"])
  }

  @Test("A form built from its set passes")
  func matchingFormPasses() {
    #expect(
      ManifestValidator.validate(Self.manifest(settings: Self.matchingForm), secretKeys: []).isEmpty
    )
  }

  @Test("A handle the form dropped, and a form field with no handle, are both refused")
  func driftIsRefusedBothWays() {
    let id = ServiceIdentifier("app.example.fields")
    let problems = ManifestValidator.validate(
      Self.manifest(settings: [
        .field(FieldDescriptor(\ExampleFields.name, label: "Name", kind: .text())),
        .field(FieldDescriptor(\ExampleFields.enabled, label: "Enabled", kind: .toggle())),
        .field(FieldDescriptor(key: "extra", label: "Extra", kind: .text())),
      ]), secretKeys: [])
    #expect(
      problems == [
        .fieldWithoutHandle(service: id, field: "extra"),
        .handleWithoutField(service: id, field: "port"),
      ])
  }

  @Test("A handle whose type the field's kind does not store is refused")
  func typeMustMatchKind() {
    let problems = ManifestValidator.validate(
      Self.manifest(settings: [
        .field(FieldDescriptor(\ExampleFields.name, label: "Name", kind: .toggle())),
        .field(FieldDescriptor(\ExampleFields.enabled, label: "Enabled", kind: .text())),
        .field(FieldDescriptor(\ExampleFields.port, label: "Port", kind: .url)),
      ]), secretKeys: [])
    #expect(problems.count == 3)
    #expect(problems.allSatisfy { if case .handleDoesNotReadKind = $0 { true } else { false } })
  }

  @Test("A built-in with fields must name its set; a manifest arriving as data need not")
  func builtInsNameTheirSet() {
    let form: [FormElement] = [.field(FieldDescriptor(key: "name", label: "Name", kind: .text()))]
    #expect(
      ManifestValidator.validate(Self.manifest(fields: nil, settings: form), secretKeys: [])
        == [.fieldsWithoutFieldSet(service: ServiceIdentifier("app.example.fields"))])
    #expect(
      ManifestValidator.validate(
        Self.manifest(fields: nil, settings: form, isBuiltIn: false), secretKeys: []
      ).isEmpty)
  }

  @Test("Which kinds each codec reads")
  func codecKinds() {
    let integers = FieldKind.select(options: [FieldOption(value: "443", label: "443")])
    let words = FieldKind.select(options: [FieldOption(value: "us", label: "US")])
    #expect(ManifestFieldCodec.integer.accepts(.number()))
    #expect(ManifestFieldCodec.integer.accepts(integers))
    #expect(!ManifestFieldCodec.integer.accepts(words))
    #expect(!ManifestFieldCodec.integer.accepts(.text()))
    #expect(ManifestFieldCodec.flag(whenUnreadable: false).accepts(.toggle()))
    #expect(!ManifestFieldCodec.flag(whenUnreadable: false).accepts(.text()))
    #expect(ManifestFieldCodec.text.accepts(words))
    #expect(ManifestFieldCodec.text.accepts(.eventSubscription))
    #expect(!ManifestFieldCodec.text.accepts(.toggle()))
    #expect(!ManifestFieldCodec.text.accepts(.number()))
  }

  @Test("What a handle stores is what it reads back")
  func encodeRoundTrips() {
    let fields = ExampleFields()
    #expect(fields.enabled.decode(fields.enabled.encode(true)))
    #expect(!fields.enabled.decode(fields.enabled.encode(false)))
    #expect(fields.port.decode(fields.port.encode(42)) == 42)
    #expect(fields.port.decode(fields.port.encode(nil)) == nil)
    #expect(fields.name.decode(fields.name.encode(" kept as typed ")) == " kept as typed ")
  }

  @Test("A condition and a storage key name a field by its handle")
  func keyPathsNameTheKey() {
    let manifest = Self.manifest(settings: Self.matchingForm)
    #expect(FieldCondition(\ExampleFields.enabled, equals: "true").field == "enabled")
    #expect(manifest.storageKey(for: \ExampleFields.port) == "app.example.fields.port")
    #expect(manifest.declaresFields(ExampleFields.self))
  }
}
