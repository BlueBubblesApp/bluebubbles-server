//  ServiceFormModel
//  What a service's configuration form holds and does, off the view.
//
//  Kept on the view as `@State` (the draft, the stored values, the secret presences, the errors and
//  the tick) with its own load, commit and save, the validation guard can go unconnected unnoticed:
//  `ServiceFormLayout.validationFailure` can be unit-tested while nothing calls it on the way to
//  the store, because the one function that should, `save`, sits on a view no test can reach. Here
//  the sequence is a model's, and `ServiceFormModelTests` drives it: load, edit, commit, the
//  refusal that never reaches the store, Done.
//
//  ONE `FieldEditor` PER FIELD, the same lifecycle a settings row runs, so a secret is read
//  when somebody asks and not when the form opens, an edit left on screen is kept rather
//  than written as the form goes away, and a write that lands flashes the field's own tick.
//  What the form decides from the values (grouping, which fields a condition admits, the
//  footnotes, the refusals) stays `ServiceFormLayout`'s.
//
//  TEXT COMMITS ON RETURN, ON FOCUS LOSS OR ON DONE; A CLICK COMMITS AT ONCE. Every proxy
//  service watches its own fields and answers a change with `.restart`, so a form that wrote
//  per keystroke restarted the tunnel once per character typed into its token and handed each
//  partial token to the vendor's binary. A toggle, a picker, a date or a chosen path is a
//  finished decision and goes straight through `choose`. A commit that changes nothing is
//  skipped: every proxy restarts on a change to its own fields, so a no-op write would still
//  cost a reconnect and a new address.

import BBCore
import BBServiceKit
import BlueBubblesAppCore
import Observation

@MainActor
@Observable
final class ServiceFormModel {

  let manifest: ServiceManifest

  /// One editor per field, by the field's RELATIVE key. Relative because `visibleWhen` names
  /// a sibling field, and resolving a condition would otherwise mean re-deriving the
  /// namespace on every keystroke.
  @ObservationIgnored private let editors: [String: FieldEditor<String>]

  /// Why the form could not be read. While there is one the fields are drawn but cannot be
  /// touched: a blank where a value could not be read is not a value anybody chose, and a
  /// click on it would write over a value that is still stored.
  private(set) var loadError: String?

  init(manifest: ServiceManifest, settings: SettingsModel) {
    self.manifest = manifest
    var editors: [String: FieldEditor<String>] = [:]
    for field in manifest.fields {
      editors[field.key] = .manifestField(
        storageKey: manifest.storageKey(for: field.key), isSecret: field.isSecret,
        settingsModel: settings)
    }
    self.editors = editors
  }

  /// The editor for `field`. Every field the manifest declares has one.
  func editor(_ field: FieldDescriptor) -> FieldEditor<String> {
    editor(forKey: field.key)
  }

  private func editor(forKey key: String) -> FieldEditor<String> {
    guard let editor = editors[key] else {
      // swiftlint:disable:next no_precondition_failure - a field its own manifest lacks
      preconditionFailure("\(key) is not a field of \(manifest.id.rawValue)")
    }
    return editor
  }

  // MARK: - What the form shows

  /// Every field's value as the form shows it: the draft. A field with nothing stored and
  /// nothing typed is absent rather than empty, so a switch draws its manifest default.
  var values: [String: String] {
    var values: [String: String] = [:]
    for (key, editor) in editors where editor.stored != nil || !editor.draft.isEmpty {
      values[key] = editor.draft
    }
    return values
  }

  /// What the store holds for each field, as last read or written.
  var committed: [String: String] {
    editors.compactMapValues { $0.stored }
  }

  /// What is said under a field: `ServiceFormLayout`'s footnotes over this form's state.
  func footnotes(for field: FieldDescriptor) -> [SettingsFootnote] {
    let editor = editor(field)
    return ServiceFormLayout.footnotes(
      for: field, values: values, committed: committed, writeError: editor.error,
      secret: field.isSecret
        ? SecretFieldPolicy.note(
          for: editor.secretPresence,
          isLoaded: editor.isRevealed || !editor.draft.isEmpty,
          revealable: field.kind != .paragraph)
        : nil)
  }

  // MARK: - Reading

  /// Reads every field. A field holding an edit keeps it, and so does the one being typed
  /// in: the write that moved the namespace was somebody else's field, or this form's own
  /// commit of another. Then an edit kept from the last time the form was torn down goes back
  /// into its field, still unsaved.
  func load(editing: String? = nil) async {
    do {
      for field in manifest.fields {
        try await editor(field).load(draft: field.key == editing ? .keep : .followStore)
      }
    } catch {
      loadError =
        "The \(manifest.name) settings could not be read. " + DiagnosticText.sentence(for: error)
      return
    }
    loadError = nil
    for field in manifest.fields { editor(field).restoreKeptDraft() }
  }

  // MARK: - Writing

  /// Commits one text field's draft, if it differs from what is stored. Answers whether the
  /// field now holds what is stored.
  @discardableResult
  func commit(_ key: String) async -> Bool {
    guard let field = manifest.fields.first(where: { $0.key == key }) else { return true }
    let editor = editor(field)
    guard editor.hasEdit else { return true }
    return await save(field, editor.draft, revertingDraft: false)
  }

  /// A control whose change IS the decision: a switch, a picker, a tick, a date, a path.
  /// Written at once; a refused write puts the control back where the store has it.
  func choose(_ value: String, for key: String) async {
    guard let field = manifest.fields.first(where: { $0.key == key }) else { return }
    let editor = editor(field)
    editor.draft = value
    guard editor.hasEdit else { return }
    await save(field, value, revertingDraft: true)
  }

  /// Commits every field holding an edit, for a sheet's Done: a click on a button does not
  /// take focus from the field being edited, so without this the last field typed in would be
  /// the one not saved. Answers whether all of them landed.
  func commitAll() async -> Bool {
    var allLanded = true
    for field in manifest.fields where editor(field).hasEdit {
      if await !commit(field.key) { allLanded = false }
    }
    return allLanded
  }

  /// Writes one field. Answers whether it landed.
  ///
  /// REFUSED BEFORE IT IS STORED, not after the service has tried to use it. Written to the
  /// store, an invalid value restarts the service on the change to its own field, and a
  /// zrok reserved name the vendor refuses is refused again on every restart; the
  /// person got a red footnote under a value that had already been saved. The footnote is
  /// already saying why, so this returns quietly, and the draft is left as typed: clearing it
  /// would throw away what the person typed while telling them to correct it.
  @discardableResult
  private func save(_ field: FieldDescriptor, _ value: String, revertingDraft: Bool) async
    -> Bool
  {
    guard ServiceFormLayout.validationFailure(field, values: values) == nil else { return false }
    return await editor(field).save(value, onRefusal: revertingDraft ? .revert : .keepTyped)
  }

  // MARK: - Leaving mid-edit

  /// Keeps every uncommitted edit as the form goes away, rather than writing it: a form being
  /// torn down cannot show what a write refused.
  func keepUncommittedDrafts() {
    for field in manifest.fields {
      let editor = editor(field)
      editor.keep(editor.hasEdit ? editor.draft : nil)
    }
  }
}
