//  ServiceFormModelTests
//  A service's form, driven the way the sheet drives it: load, type, commit, Done.
//
//  The case worth a suite is the one that was once unwired. `validationFailure` was tested on
//  its own for as long as nothing called it on the way to the store, so an invalid zrok name
//  was written, the tunnel restarted on its own field, and the person got a red footnote
//  under a value already saved. These assert the SEQUENCE: what reaches the store, and what
//  does not.

import BBServiceKit
import BBSettings
import BBTestSupport
import Testing

@testable import BlueBubblesApp
@testable import BlueBubblesAppCore

@Suite("Service form model")
@MainActor
struct ServiceFormModelTests {

  /// A form shaped like zrok's: a token, a reserved name with a pattern, a switch.
  private static let manifest = ServiceManifest(
    id: ServiceIdentifier("app.example.form"), name: "Example", summary: "A form under test.",
    category: .system,
    settings: [
      .header("Account"),
      .field(
        FieldDescriptor(key: "token", label: "Token", kind: .text(), isSecret: true)),
      .field(
        FieldDescriptor(
          key: "reserved_name", label: "Reserved Name", kind: .text(),
          validation: FieldValidation(
            pattern: "[a-z0-9]{4,32}", message: "lowercase letters and digits, 4 to 32."))),
      .field(FieldDescriptor(key: "reserve", label: "Reserve", kind: .toggle(default: false))),
      .field(FieldDescriptor(key: "port", label: "Port", kind: .number(range: 1...65_535))),
    ])

  private static func key(_ field: String) -> String { manifest.storageKey(for: field) }

  private static func form() async throws -> (ServiceFormModel, SettingsModel) {
    let settings = SettingsModel()
    await settings.attach(try await TestSettings.store())
    let form = ServiceFormModel(manifest: manifest, settings: settings)
    await form.load()
    return (form, settings)
  }

  private static func field(_ key: String) throws -> FieldDescriptor {
    try #require(manifest.fields.first { $0.key == key })
  }

  @Test("A valid edit is written on commit, and only then")
  func commitWrites() async throws {
    let (form, settings) = try await Self.form()
    let name = try form.editor(Self.field("reserved_name"))
    name.draft = "mytunnel"
    #expect(try await settings.string(forKey: Self.key("reserved_name")) == nil)

    #expect(await form.commit("reserved_name"))
    #expect(try await settings.string(forKey: Self.key("reserved_name")) == "mytunnel")
    #expect(form.committed["reserved_name"] == "mytunnel")
    #expect(name.justSaved)
  }

  /// REGRESSION. The guard existed only as a comment; the value reached the store.
  @Test("A value the field's own rule refuses never reaches the store")
  func validationRefusesBeforeTheWrite() async throws {
    let (form, settings) = try await Self.form()
    let name = try form.editor(Self.field("reserved_name"))
    name.draft = "Not Valid!"

    #expect(await !form.commit("reserved_name"))
    #expect(try await settings.string(forKey: Self.key("reserved_name")) == nil)
    // What was typed stays, under the reason, to be corrected.
    #expect(name.draft == "Not Valid!")
    #expect(
      try form.footnotes(for: Self.field("reserved_name")).contains { $0.kind == .error })
  }

  @Test("A number outside its range is refused, not clamped")
  func rangeRefusesBeforeTheWrite() async throws {
    let (form, settings) = try await Self.form()
    try form.editor(Self.field("port")).draft = "70000"
    #expect(await !form.commit("port"))
    #expect(try await settings.string(forKey: Self.key("port")) == nil)
  }

  @Test("Done commits every edit, and answers false while one is refused")
  func commitAll() async throws {
    let (form, settings) = try await Self.form()
    try form.editor(Self.field("reserved_name")).draft = "Not Valid!"
    try form.editor(Self.field("port")).draft = "8080"

    #expect(await !form.commitAll())
    // The valid one landed anyway: Done is "save what can be saved, and stay open".
    #expect(try await settings.string(forKey: Self.key("port")) == "8080")

    try form.editor(Self.field("reserved_name")).draft = "valid1"
    #expect(await form.commitAll())
    #expect(try await settings.string(forKey: Self.key("reserved_name")) == "valid1")
  }

  @Test("A commit that changes nothing writes nothing")
  func noOpCommit() async throws {
    let (form, settings) = try await Self.form()
    #expect(await form.commit("reserved_name"))
    #expect(try await settings.string(forKey: Self.key("reserved_name")) == nil)
  }

  @Test("A switch is written as soon as it moves, and draws its default until then")
  func choose() async throws {
    let (form, settings) = try await Self.form()
    #expect(form.values["reserve"] == nil)
    await form.choose("true", for: "reserve")
    #expect(try await settings.string(forKey: Self.key("reserve")) == "true")
    #expect(form.values["reserve"] == "true")
  }

  @Test("Opening the form does not read its secret")
  func secretUnreadOnOpen() async throws {
    let settings = SettingsModel()
    await settings.attach(try await TestSettings.store())
    try await settings.set("a-token-value", forKey: Self.key("token"), isSecret: true)
    let form = ServiceFormModel(manifest: Self.manifest, settings: settings)
    await form.load()

    let token = try form.editor(Self.field("token"))
    #expect(!token.isRevealed)
    #expect(token.draft.isEmpty)
    #expect(token.secretPresence == .stored(.persistedStore))
    #expect(form.values["token"] == nil)
  }

  @Test("An edit left in the form comes back, unsaved, when it is opened again")
  func keptDraftsComeBack() async throws {
    let (form, settings) = try await Self.form()
    try form.editor(Self.field("reserved_name")).draft = "halfway"
    form.keepUncommittedDrafts()
    // Nothing was written on the way out.
    #expect(try await settings.string(forKey: Self.key("reserved_name")) == nil)

    let reopened = ServiceFormModel(manifest: Self.manifest, settings: settings)
    await reopened.load()
    #expect(try reopened.editor(Self.field("reserved_name")).draft == "halfway")
    #expect(try reopened.editor(Self.field("reserved_name")).hasEdit)
  }

  @Test("With no server the form says it could not be read")
  func loadFailure() async {
    let form = ServiceFormModel(manifest: Self.manifest, settings: SettingsModel())
    await form.load()
    #expect(form.loadError?.contains("could not be read") == true)
  }
}
