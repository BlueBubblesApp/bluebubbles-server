//  FieldEditor
//  One editable setting's lifecycle, for the settings row and the service form alike.
//
//  Both screens edit a stored value through a control: they read it (a secret only when
//  somebody asks), hold a draft while it is typed, write it on a commit, say why a write was
//  refused, keep an uncommitted edit when the screen goes away, and flash a tick when a write
//  lands. Two copies of that, one per screen, drift: one clearing its tick a fixed time after
//  ANY save loses a second save's tick early, while the other clears it only if it is still
//  its own. The secret rules (read on click, keep a draft over a reveal, never write on the
//  way out) would have to be kept identical by hand, and that is the kind of rule a copy
//  forgets.
//
//  So the lifecycle is this one type, and each screen builds one per field over a `Door` that
//  says how that field reaches `SettingsModel`: an `AnySetting` for a row, a manifest field's
//  storage key for the form. What a row DECIDES from its state (its footnotes, whether it is
//  locked, what a commit would write) stays `SettingRowState`'s and `ServiceFormLayout`'s;
//  what it DOES is here, and `FieldEditorTests` asserts it once for both.
//
//  `Value` is what the store hands back: a `SettingBox` for a typed setting, a `String` for a
//  manifest field. The draft is always text, because every control that drafts is a text
//  field; `text` is how a stored value reads as one.

import BBCore
import BBSettings
import BlueBubblesAppCore
import Observation

@MainActor
@Observable
final class FieldEditor<Value: Equatable & Sendable> {

  /// How one field reaches the settings door.
  struct Door {
    /// The storage key: what a kept draft is filed under.
    let key: String
    let isSecret: Bool
    /// The stored value; nil when nothing is stored. For a secret this IS the read, and runs
    /// only from `reveal` (or a re-read of a secret already revealed).
    let read: @MainActor () async throws -> Value?
    /// What is known about a secret without reading it.
    let presence: @MainActor () async throws -> SecretPresence
    /// Whether the Keychain refused the last read of this key. Asked, never inferred from an
    /// empty read: a secret set to the empty string reads the same as one that failed.
    let isUnreadable: @MainActor () async throws -> Bool
    /// The write. Every writer on `SettingsModel` runs as the operator.
    let write: @MainActor (Value) async throws -> Void
  }

  let door: Door
  /// A stored value as the text a draft of it would hold.
  private let text: (Value) -> String
  /// What a field that stores nothing reads as once it has been read: a revealed secret
  /// that holds nothing is still a secret that has been read.
  private let empty: Value
  /// Where an uncommitted edit is kept while the screen is away.
  private let drafts: SettingsModel

  /// What the store holds, as last read or written. Nil before the first read, and for a
  /// secret until somebody reveals it: that nil is the whole record of whether a secret has
  /// been read, so there is no second flag to disagree with it.
  private(set) var stored: Value?

  /// What the field holds now, which is not what is stored until it commits.
  var draft = ""

  /// The value a switch or picker is writing, shown over `stored` until the write ends; see
  /// `OptimisticWrite`. A text field never reads it: its draft is what it shows.
  var pending: OptimisticPending<Value>?

  /// What is known about a secret that has not been read. `.absent` for any other field.
  private(set) var secretPresence: SecretPresence = .absent

  /// Why the last read or write of this field failed, in the store's own words.
  private(set) var error: String?

  /// True for a moment after a write lands, for the field's tick.
  private(set) var justSaved = false

  /// How long the tick shows. A new write restarts it, so the tick under a second save is
  /// that save's and is not cut short by the first one's timer.
  @ObservationIgnored private let flashDuration: Duration
  @ObservationIgnored private let flash = OwnedTask()

  init(
    door: Door, drafts: SettingsModel, text: @escaping (Value) -> String, empty: Value,
    flashDuration: Duration = .seconds(1.6)
  ) {
    self.door = door
    self.drafts = drafts
    self.text = text
    self.empty = empty
    self.flashDuration = flashDuration
  }

  // MARK: - What it holds

  /// The stored value as text; empty when nothing is stored or nothing has been read.
  var storedText: String { stored.map(text) ?? "" }

  /// Whether the draft holds something the store has not been given.
  var hasEdit: Bool { draft != storedText }

  /// Whether a secret's value has been read into the field.
  var isRevealed: Bool { door.isSecret && stored != nil }

  /// What a kept edit was typed over, checked before it is put back
  /// (`SettingsModel.takeDraft`). The empty string for a secret, which is never read to be
  /// compared: a token the person typed is theirs whatever the Keychain now holds.
  var draftBase: String { door.isSecret ? "" : storedText }

  /// What `SecretField` needs to draw itself.
  func secretField(fallback: String) -> SecretFieldState {
    SecretFieldState(presence: secretPresence, isLoaded: isRevealed, fallback: fallback)
  }

  // MARK: - Reading

  /// Reads what the store holds.
  ///
  /// A SECRET IS NOT READ HERE. Its presence is, which says whether anything is stored
  /// without materializing it (no access panel on the legacy Keychain, no token sitting in a
  /// draft for the life of the screen); the value is read only by `reveal`. A secret already
  /// revealed is read again, because the person is looking at it: blanking it under them would
  /// read as the token disappearing, and keeping the old read would show a token a reset has
  /// since replaced.
  ///
  /// The draft follows the stored value unless the field holds an edit, or `.keep` says it
  /// is being typed in: a re-read prompted by somebody else's write must not yank half-typed
  /// text out from under the person typing it.
  ///
  /// Throws, and leaves everything as it was, when the read fails; the screen decides
  /// whether that is one field's footnote or the whole form's.
  func load(draft draftPolicy: DraftOnLoad = .followStore) async throws {
    let keep = draftPolicy == .keep || hasEdit
    if door.isSecret {
      secretPresence = try await door.presence()
      if stored != nil { stored = try await door.read() ?? empty }
    } else {
      stored = try await door.read()
    }
    if !keep { draft = storedText }
  }

  /// Reads a secret out of the Keychain, for the eye. Answers whether there is now something
  /// to show.
  ///
  /// Nothing to do when it is already read, and nothing done over a draft the person is
  /// part-way through typing: that text is theirs, and overwriting it to show what it is
  /// replacing is the opposite of what pressing the eye asks.
  func reveal() async -> Bool {
    guard door.isSecret, stored == nil, !hasEdit else { return true }
    do {
      let value = try await door.read()
      secretPresence = try await door.presence()
      // THE READ FAILING IS NOT THE READ RETURNING NOTHING. A refused Keychain read resolves
      // to the declared default, which is exactly what a secret set to the empty string reads
      // as; only `isUnreadable` tells them apart. Reporting a blank field as a Keychain fault
      // would send somebody off to replace a token they did not need to. Not reported again
      // from here: the store has already raised the real failure, with its real status.
      if try await door.isUnreadable() {
        secretPresence = .unreadable
        return false
      }
      // A secret that holds nothing still counts as read: the field is showing the store.
      stored = value ?? empty
      draft = storedText
      return true
    } catch {
      self.error = DiagnosticText.sentence(for: error)
      return false
    }
  }

  /// Forgets a revealed secret as it is hidden, so the next reveal is a fresh read rather
  /// than a mask lifted off a value the screen has been holding all along. An uncommitted
  /// edit stays: it is the person's text, not the store's.
  func forget() {
    guard door.isSecret, stored != nil, !hasEdit else { return }
    stored = nil
    draft = ""
  }

  // MARK: - Writing

  /// Writes `value`. Answers whether it landed.
  ///
  /// Nothing is applied before the write lands: a refused password would otherwise sit in
  /// the field looking saved beside the sentence saying it was not. A refusal is said under
  /// the field in the store's own words. The draft keeps what was typed, still marked
  /// unsaved, so the person can correct it; `.revert` is for a control whose draft IS its
  /// position (a switch, a picker), which must snap back to what is stored rather than read
  /// as a setting that took.
  @discardableResult
  func save(_ value: Value, onRefusal refusal: DraftOnRefusal = .keepTyped) async -> Bool {
    do {
      try await door.write(value)
    } catch {
      self.error = DiagnosticText.sentence(for: error)
      if refusal == .revert { draft = storedText }
      return false
    }
    // A secret just written is one the person already knows, and the field holds it: kept
    // as read, or the next load would return the field to its unread state and blank it.
    stored = value
    error = nil
    drafts.discardDraft(for: door.key)
    showSaved()
    return true
  }

  /// Puts a failure that is this field's but not its write's (a read the screen made for it)
  /// where the field's own failures are said.
  func report(_ error: (any Error)?) {
    self.error = error.map(DiagnosticText.sentence(for:))
  }

  private func showSaved() {
    justSaved = true
    let duration = flashDuration
    flash.run { @MainActor [weak self] in
      try? await Task.sleep(for: duration)  // Only cancellation, by the next save.
      guard !Task.isCancelled else { return }
      self?.justSaved = false
    }
  }

  // MARK: - Leaving mid-edit

  /// Keeps an uncommitted edit while the screen is away, rather than writing it: a screen
  /// being torn down is the one place that cannot show what a write refused. `text` is the
  /// edit to keep, or nil when there is none worth keeping (the screen's decision: a value
  /// set on the command line is not an edit of anyone's).
  func keep(_ text: String?) {
    guard let text else { return }
    drafts.keepDraft(text, typedOver: draftBase, for: door.key)
  }

  /// Puts back an edit kept when the screen last went away, if the stored value is still
  /// the one it was typed over. Run after `load`.
  func restoreKeptDraft() {
    guard let kept = drafts.takeDraft(for: door.key, ifStillOver: draftBase) else { return }
    draft = kept
  }
}

// MARK: - The two doors

extension FieldEditor where Value == SettingBox {

  /// A typed setting's row. A number drafts as its digits; everything else as its text.
  static func setting(_ setting: AnySetting, settingsModel: SettingsModel) -> FieldEditor {
    let isNumber: Bool = {
      if case .number = setting.presentation.control { return true }
      return false
    }()
    // Writes through `SettingsModel`, whose every writer runs as the operator.
    return FieldEditor(
      door: Door(
        key: setting.key, isSecret: setting.isSecret,
        read: { try await settingsModel.read(setting) },
        presence: { try await settingsModel.presence(setting) },
        isUnreadable: { try await settingsModel.isUnreadable(setting.key) },
        write: { try await settingsModel.write(setting, $0) }),
      drafts: settingsModel,
      text: { box in isNumber ? String(box.intValue ?? 0) : box.stringValue ?? "" },
      empty: .string(""))
  }
}

extension FieldEditor where Value == String {

  /// A manifest field, under its fully qualified storage key.
  static func manifestField(
    storageKey key: String, isSecret: Bool, settingsModel: SettingsModel
  ) -> FieldEditor {
    // Writes through `SettingsModel`, whose every writer runs as the operator.
    FieldEditor(
      door: Door(
        key: key, isSecret: isSecret,
        read: { try await settingsModel.string(forKey: key) },
        presence: { try await settingsModel.presence(ofSecretKey: key) },
        isUnreadable: { try await settingsModel.isUnreadable(key) },
        write: { try await settingsModel.set($0, forKey: key, isSecret: isSecret) }),
      drafts: settingsModel, text: { $0 }, empty: "")
  }
}

/// What `FieldEditor.load(draft:)` does with the draft once the stored value is read.
enum DraftOnLoad {
  /// The draft becomes the stored value, unless the field holds an edit.
  case followStore
  /// The draft is left as it is: the person is typing in it.
  case keep
}

/// What `FieldEditor.save(_:onRefusal:)` does with the draft when the write is refused.
enum DraftOnRefusal {
  /// The typed text stays, marked unsaved, for the person to correct.
  case keepTyped
  /// The draft goes back to what is stored: for a control whose draft is its position.
  case revert
}
