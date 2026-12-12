//  FieldEditorTests
//  One field's lifecycle, asserted once for both screens that edit one.
//
//  The settings row and the service form each kept their own copy of these rules, and the
//  copies drifted. Each rule is asserted here through BOTH doors (a typed setting and a
//  manifest field) wherever it applies to both, against a real store over a secret store
//  that counts its reads: "a secret is read when somebody asks" is a claim about reads, and
//  only a count can hold it.

import BBCore
import BBSettings
import BBTestSupport
import Foundation
import Testing
import os

@testable import BlueBubblesApp
@testable import BlueBubblesAppCore

@Suite("Field editor")
@MainActor
struct FieldEditorTests {

  /// A secret store that counts how often a value is materialized, and can refuse.
  final class CountingSecrets: SecretStore, Sendable {
    private let state = OSAllocatedUnfairLock<
      (values: [String: String], reads: Int, refuses: Bool)
    >(
      initialState: ([:], 0, false))
    var reads: Int { state.withLock { $0.reads } }
    func refuseReads() { state.withLock { $0.refuses = true } }

    func get(_ key: String) throws -> String? {
      try state.withLock { state in
        state.reads += 1
        if state.refuses { throw SettingsError.keychainUnavailable(key: key, status: -25_293) }
        return state.values[key]
      }
    }
    func set(_ key: String, value: String) throws {
      state.withLock { $0.values[key] = value }
    }
    func delete(_ key: String) throws { state.withLock { _ = $0.values.removeValue(forKey: key) } }
    func contains(_ key: String) throws -> Bool { state.withLock { $0.values[key] != nil } }
  }

  /// A manifest field's key, in a namespace nothing declares.
  private static let tokenKey = "app.example.field.token"

  private static func settings(_ secrets: CountingSecrets) async throws -> SettingsModel {
    let settings = SettingsModel()
    await settings.attach(try await TestSettings.store(secrets: secrets))
    return settings
  }

  /// The two doors over the same kind of secret: the server password as a row, and a
  /// manifest token as a form field.
  enum Door: CaseIterable, Sendable { case row, form }

  /// Stores `value` through the door's own write, then hands back a fresh editor, as a
  /// screen opening would.
  private static func secretEditor(
    _ door: Door, settings: SettingsModel, storing value: String?
  ) async throws -> any SecretEditing {
    switch door {
    case .row:
      let make = { FieldEditor.setting(Settings.password.erased, settingsModel: settings) }
      if let value { #expect(await make().save(.string(value))) }
      return make()
    case .form:
      let make = {
        FieldEditor.manifestField(storageKey: tokenKey, isSecret: true, settingsModel: settings)
      }
      if let value { #expect(await make().save(value)) }
      return make()
    }
  }

  // MARK: - Secrets

  @Test("Opening a secret field reads its presence, never its value", arguments: Door.allCases)
  func secretIsNotReadOnLoad(_ door: Door) async throws {
    let secrets = CountingSecrets()
    let settings = try await Self.settings(secrets)
    let editor = try await Self.secretEditor(
      door, settings: settings, storing: "Strong-Test-Passphrase-42")
    let before = secrets.reads

    try await editor.load(keepingDraft: false)

    #expect(secrets.reads == before, "loading the field read the secret")
    #expect(editor.secretPresence == .stored(.persistedStore))
    #expect(!editor.isRevealed)
    #expect(editor.draft.isEmpty)
  }

  @Test("The eye reads the secret, and hiding it forgets it again", arguments: Door.allCases)
  func revealAndForget(_ door: Door) async throws {
    let secrets = CountingSecrets()
    let settings = try await Self.settings(secrets)
    let editor = try await Self.secretEditor(
      door, settings: settings, storing: "Strong-Test-Passphrase-42")
    try await editor.load(keepingDraft: false)

    #expect(await editor.reveal())
    #expect(editor.isRevealed)
    #expect(editor.draft == "Strong-Test-Passphrase-42")

    editor.forget()
    #expect(!editor.isRevealed)
    #expect(editor.draft.isEmpty)
    // A second reveal is a fresh read, not a mask lifted off a value held all along.
    let before = secrets.reads
    #expect(await editor.reveal())
    #expect(secrets.reads > before)
  }

  @Test("A reveal over a half-typed secret leaves the typing alone", arguments: Door.allCases)
  func revealKeepsAnEdit(_ door: Door) async throws {
    let secrets = CountingSecrets()
    let settings = try await Self.settings(secrets)
    let editor = try await Self.secretEditor(
      door, settings: settings, storing: "Strong-Test-Passphrase-42")
    try await editor.load(keepingDraft: false)
    editor.draft = "half-typ"
    let before = secrets.reads

    #expect(await editor.reveal())
    #expect(editor.draft == "half-typ")
    #expect(secrets.reads == before)

    // And hiding it keeps the typing too: it is the person's text, not the store's.
    editor.forget()
    #expect(editor.draft == "half-typ")
  }

  /// A refused read and a secret set to nothing read the same; only the store can say which.
  @Test("A Keychain that refuses is said as unreadable, not as empty", arguments: Door.allCases)
  func unreadable(_ door: Door) async throws {
    let secrets = CountingSecrets()
    let settings = try await Self.settings(secrets)
    let editor = try await Self.secretEditor(
      door, settings: settings, storing: "Strong-Test-Passphrase-42")
    try await editor.load(keepingDraft: false)
    secrets.refuseReads()

    #expect(await !editor.reveal())
    #expect(editor.secretPresence == .unreadable)
    #expect(!editor.isRevealed)
  }

  // MARK: - Writing

  @Test("A refused write says why, keeps the typing, and changes nothing stored")
  func refusedWriteKeepsTheDraft() async throws {
    let settings = try await Self.settings(CountingSecrets())
    let editor = FieldEditor.setting(Settings.password.erased, settingsModel: settings)
    try await editor.load()
    editor.draft = "short"

    #expect(await !editor.save(.string("short")))
    #expect(editor.error != nil)
    #expect(editor.draft == "short")
    #expect(editor.stored == nil)
    #expect(!editor.justSaved)
  }

  @Test("A switch whose write is refused goes back to what is stored")
  func refusedChoiceReverts() async throws {
    let settings = try await Self.settings(CountingSecrets())
    let editor = FieldEditor.setting(Settings.password.erased, settingsModel: settings)
    try await editor.load()
    editor.draft = "short"

    #expect(await !editor.save(.string("short"), revertingDraft: true))
    #expect(editor.draft == editor.storedText)
  }

  @Test("A write that lands is stored, ticked, and clears the kept edit")
  func writeLands() async throws {
    let settings = try await Self.settings(CountingSecrets())
    let editor = FieldEditor.manifestField(
      storageKey: "app.example.field.name", isSecret: false, settingsModel: settings)
    settings.keepDraft("old edit", typedOver: "", for: "app.example.field.name")
    editor.draft = "chosen"

    #expect(await editor.save("chosen"))
    #expect(editor.stored == "chosen")
    #expect(!editor.hasEdit)
    #expect(editor.justSaved)
    #expect(editor.error == nil)
    #expect(settings.takeDraft(for: "app.example.field.name", ifStillOver: "") == nil)
  }

  /// The drift that made this type: one copy cleared the tick on the first save's timer,
  /// cutting the second save's tick short.
  @Test("A second save restarts the tick rather than inheriting the first one's timer")
  func tickBelongsToTheLatestSave() async throws {
    let settings = try await Self.settings(CountingSecrets())
    let editor = FieldEditor(
      door: .init(
        key: "app.example.field.name", isSecret: false,
        read: { try await settings.string(forKey: "app.example.field.name") },
        presence: { .absent }, isUnreadable: { false },
        write: { try await settings.set($0, forKey: "app.example.field.name", isSecret: false) }),
      drafts: settings, text: { $0 }, empty: "", flashDuration: .milliseconds(50))

    #expect(await editor.save("one"))
    #expect(await editor.save("two"))
    #expect(editor.justSaved)
    try await waitUntil("the tick to clear") { !editor.justSaved }
  }

  // MARK: - Leaving mid-edit

  @Test("An edit left on screen is kept, and comes back over the value it was typed over")
  func keptDraftComesBack() async throws {
    let settings = try await Self.settings(CountingSecrets())
    let key = "app.example.field.name"
    let make = {
      FieldEditor.manifestField(storageKey: key, isSecret: false, settingsModel: settings)
    }
    #expect(await make().save("stored"))

    let leaving = make()
    try await leaving.load()
    leaving.draft = "typed"
    leaving.keep(leaving.hasEdit ? leaving.draft : nil)

    let returning = make()
    try await returning.load()
    returning.restoreKeptDraft()
    #expect(returning.draft == "typed")
    #expect(returning.hasEdit)
  }

  @Test("An edit over a value that has since moved is dropped, not written over the new one")
  func keptDraftOverAMovedValueIsDropped() async throws {
    let settings = try await Self.settings(CountingSecrets())
    let key = "app.example.field.name"
    let make = {
      FieldEditor.manifestField(storageKey: key, isSecret: false, settingsModel: settings)
    }
    #expect(await make().save("stored"))
    let leaving = make()
    try await leaving.load()
    leaving.draft = "typed"
    leaving.keep(leaving.draft)

    // Somebody else writes the field while the screen is away.
    #expect(await make().save("moved"))

    let returning = make()
    try await returning.load()
    returning.restoreKeptDraft()
    #expect(returning.draft == "moved")
  }

  @Test("A re-read keeps a field's edit, and moves a field without one")
  func reloadKeepsEdits() async throws {
    let settings = try await Self.settings(CountingSecrets())
    let key = "app.example.field.name"
    let make = {
      FieldEditor.manifestField(storageKey: key, isSecret: false, settingsModel: settings)
    }
    let editing = make()
    let idle = make()
    try await editing.load()
    try await idle.load()
    editing.draft = "typing"

    #expect(await make().save("written elsewhere"))
    try await editing.load()
    try await idle.load()

    #expect(editing.draft == "typing")
    #expect(idle.draft == "written elsewhere")
  }
}

/// The two editors' shared surface, so one test body can run through either door.
@MainActor
private protocol SecretEditing: AnyObject {
  var draft: String { get set }
  var isRevealed: Bool { get }
  var secretPresence: SecretPresence { get }
  func load(keepingDraft: Bool) async throws
  func reveal() async -> Bool
  func forget()
}

extension FieldEditor: SecretEditing {}
