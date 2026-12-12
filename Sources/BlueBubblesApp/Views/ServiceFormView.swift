//  ServiceFormView
//  A service's configuration, rendered from its manifest.
//
//  The counterpart to `SettingsView`: that screen is generated from settings compiled into the
//  binary, this one from a manifest that may have arrived as JSON. They deliberately look the
//  same to a user: both are built from `SettingsLayout`, so a plugin's configuration is not
//  visibly second-class, but nothing here reads a `Setting<Value>`, because a plugin has none.
//
//  Two things this renders that the core settings screen cannot:
//
//    - **Display elements.** Headers, paragraphs, notes and dividers carry no value. A form is
//      not a list of fields: zrok's setup needs a paragraph explaining what an account token is
//      and where to get one, and without somewhere to put it that explanation ends up crammed
//      into a field's help text or dropped.
//    - **Conditional fields.** `visibleWhen` hides the reserved-share inputs until reserving is
//      switched on. Shown unconditionally they invite someone to fill in a value that is then
//      ignored.
//
//  A `.header` starts a new card rather than drawing bold text inside one. That is what makes a
//  long manifest legible: zrok's twelve elements read as "Account", "Tunnel", "Advanced"
//  instead of one unbroken column, and it costs a manifest author nothing they were not
//  already writing.
//
//  WHAT THE FORM DOES IS `ServiceFormModel`'s, and each field's lifecycle is a `FieldEditor`,
//  the one a settings row runs: text is a draft committed on Return, on focus loss or on the
//  host's Done (`commitRequest`); a click commits at once; a refused write is said under the
//  field; leaving the page keeps an uncommitted edit rather than writing it, because a form
//  being torn down cannot show what a write refused. This file draws it.
//
//  THE CONTROLS ARE THE SETTINGS ROW'S: a field maps into the shared `FieldControl` and is
//  drawn by `FieldControlView` (`SettingControls.swift`), and the Keychain is described in
//  `SecretFieldPolicy`'s words. Two copies of one control lifecycle drift, and
//  the copy nobody is looking at is the one that is wrong.
//
//  FOLLOWED, NOT READ ONCE. The form reads again on every write to its manifest's namespace
//  (`SettingsModel.version(inNamespace:)`): a reset, the API, `--set`, onboarding and the
//  service itself (zrok records its reservation) all write these keys, and a form that read
//  only on appear went on showing what was there before. A field holding an edit keeps it
//  across the re-read; every other field takes the stored value. A read that fails says so
//  above the fields and leaves them untouchable.
//
//  This emits sections, NOT a page: it is placed inside a host that already scrolls, and a
//  scroll view nested in a scroll view traps the wheel over whichever one the pointer is on.
//
//  See `.claude/docs/architecture.md`.

import BBCore
import BBServiceKit
import BBSettings
import BlueBubblesAppCore
import SwiftUI

struct ServiceFormView: View {

  let manifest: ServiceManifest
  /// The one door the form reads and writes through; see `SettingsModel`.
  let settings: SettingsModel
  /// Bumped by a host's Done button to commit every field still holding an edit. A host
  /// that is a page rather than a sheet leaves it alone.
  var commitRequest = 0
  /// Called once a `commitRequest` has committed everything. Not called when a field was
  /// refused: the host stays open, with the refusal beside the field and in the alerts.
  var onCommitted: () -> Void = {}

  /// Identified by the manifest, so a host that swaps the service it shows (the setup step's
  /// connection method) gets a form, and a model, for the new one rather than the old one's.
  var body: some View {
    ServiceFormContent(
      settings: settings, commitRequest: commitRequest, onCommitted: onCommitted,
      form: ServiceFormModel(manifest: manifest, settings: settings)
    )
    .id(manifest.id)
  }
}

private struct ServiceFormContent: View {

  let settings: SettingsModel
  let commitRequest: Int
  let onCommitted: () -> Void

  /// Built once per manifest (the form is `.id`'d by it), never on a redraw.
  @BuiltOnce private var form: ServiceFormModel
  /// Which collapsed sections the user has opened, by title.
  ///
  /// View state, deliberately NOT a stored setting: whether someone expanded "Advanced" a
  /// moment ago is not configuration, and writing it into the service's namespace would put
  /// a key nothing reads next to the ones that decide how the tunnel runs.
  @State private var expanded: Set<String> = []
  /// The text field being edited, by field key. Focus leaving one is its commit.
  @FocusState private var editing: String?

  init(
    settings: SettingsModel, commitRequest: Int, onCommitted: @escaping () -> Void,
    form: @autoclosure @escaping () -> ServiceFormModel
  ) {
    self.settings = settings
    self.commitRequest = commitRequest
    self.onCommitted = onCommitted
    _form = BuiltOnce(wrappedValue: form())
  }

  private var manifest: ServiceManifest { form.manifest }
  private var values: [String: String] { form.values }

  var body: some View {
    VStack(alignment: .leading, spacing: SettingsMetrics.sectionSpacing) {
      if let loadError = form.loadError {
        ErrorLine(loadError)
      }
      ForEach(groups) { group in
        // A group whose every field is hidden by `visibleWhen` is dropped entirely
        // rather than left as an empty card, which would read as a rendering fault.
        let visible = ServiceFormLayout.visibleElements(in: group, values: values)
        if !visible.isEmpty {
          let title = group.title ?? "Configuration"
          SettingsSection(title) {
            if !group.isCollapsed || expanded.contains(title) {
              ForEach(visible) { entry in
                if entry.needsDivider { SettingsDivider() }
                render(entry.element)
              }
            } else {
              // The card stays, holding one line that says what is inside it.
              // Collapsing the header away entirely would leave the user with no
              // sign that there is anything here to open.
              Text(ServiceFormLayout.summary(of: visible))
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
          } trailing: {
            disclosureControl(for: group)
          }
          .disabled(form.loadError != nil)
        }
      }
    }
    // Read on appear and again on every write to this manifest's settings, from anywhere.
    .task(id: namespaceVersion) { await form.load(editing: editing) }
    // Focus moving off a text field commits it. Clicking away is how macOS says "done
    // with this one", and it is the case a Save button would exist to catch.
    .onChange(of: editing) { previous, _ in
      if let previous { commit(previous) }
    }
    // Done, in a sheet.
    .onChange(of: commitRequest) {
      Task {
        if await form.commitAll() { onCommitted() }
      }
    }
    // Navigating away KEEPS an uncommitted edit rather than writing it. Dropping it is the
    // one outcome worse than saving too eagerly, and writing it is a write whose refusal
    // nobody would see.
    .onDisappear { form.keepUncommittedDrafts() }
  }

  /// Moves on every write to this manifest's own settings. The model does the following; a
  /// view never subscribes on its own.
  private var namespaceVersion: UInt64 {
    settings.version(inNamespace: manifest.id)
  }

  // MARK: - Grouping

  /// The layout rules — grouping, dividers, and which fields a condition admits — are
  /// `ServiceFormLayout`, not `private func`s here. A manifest author writes against them
  /// and a test could not reach them while they sat on a View.
  private typealias Group = ServiceFormLayout.Group
  private typealias Entry = ServiceFormLayout.Entry

  private var groups: [Group] { ServiceFormLayout.groups(of: manifest.settings) }

  /// The show/hide button on a collapsed section's header, and nothing at all on any other.
  @ViewBuilder
  private func disclosureControl(for group: Group) -> some View {
    if group.isCollapsed, let title = group.title {
      let isOpen = expanded.contains(title)
      Button {
        if isOpen { expanded.remove(title) } else { expanded.insert(title) }
      } label: {
        Label(isOpen ? "Hide" : "Show", systemImage: isOpen ? "chevron.up" : "chevron.down")
          .labelStyle(.titleAndIcon)
          .font(.callout)
      }
      .buttonStyle(.borderless)
      .accessibilityLabel(isOpen ? "Hide \(title)" : "Show \(title)")
    }
  }

  @ViewBuilder
  private func render(_ element: FormElement) -> some View {
    switch element {
    case .header(let text), .collapsedHeader(let text):
      // Only reachable for a nested header a manifest emits after grouping; rendered
      // inline rather than dropped.
      Text(text).font(.headline).padding(.top, 8)

    case .paragraph(let text):
      // A minimal Markdown subset, so a manifest can emphasize a word or link to a
      // sign-up page without being able to inject arbitrary presentation.
      Text(markdown(text))
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)

    case .note(let text):
      Label {
        Text(markdown(text)).font(.callout).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      } icon: {
        Image(systemName: "info.circle").foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.vertical, 6)

    case .divider:
      SettingsDivider()

    case .field(let field):
      fieldRow(field)
    }
  }

  // MARK: - Fields

  /// One field's row: the control from the shared vocabulary (`FieldControl`), drawn by the
  /// renderer a settings row uses, in a wide row when it needs the width and the two-column
  /// label-and-control shape otherwise.
  @ViewBuilder
  private func fieldRow(_ field: FieldDescriptor) -> some View {
    let control = FieldControl(field.kind, isSecret: field.isSecret)
    if control.isWide {
      // The events picker draws its own "Send" row, so it goes in without a title around it;
      // the manifest's label would otherwise appear twice.
      if control == .eventSubscription {
        VStack(alignment: .leading, spacing: 0) {
          FieldControlView(control: control, inputs: inputs(for: field))
          ForEach(form.footnotes(for: field)) { note in note }
        }
      } else {
        SettingsWideRow(title: field.label, help: field.help) {
          FieldControlView(control: control, inputs: inputs(for: field))
          // A secret paragraph (PEM text) is never read back into the editor: `load`
          // records that one is stored and nothing more, and its footnote says so.
          ForEach(form.footnotes(for: field)) { note in note }
        }
      }
    } else {
      SettingsRow(
        title: field.label,
        help: field.help,
        // Required and empty, said plainly. A service that will not start because a field is
        // blank should say so HERE, next to the field, rather than only in a log line the
        // user never sees.
        footnotes: form.footnotes(for: field),
        controlWidth: ServiceFormLayout.reservesControlColumn(field)
          ? SettingsMetrics.controlWidth : nil
      ) {
        FieldControlView(control: control, inputs: inputs(for: field))
          .disabled(ServiceFormLayout.isDisabled(field, values: values))
          .labelsHidden()
      }
    }
  }

  /// What the shared renderer needs of this form's string-valued field: its editor's draft
  /// and commit, and a binding per kind of value, each over the field's stored text.
  private func inputs(for field: FieldDescriptor) -> FieldInputs {
    let editor = form.editor(field)
    var placeholder = ""
    var toggleDefault = false
    switch field.kind {
    case .text(let hint): placeholder = hint ?? ""
    case .url: placeholder = "https://…"
    case .toggle(let fallback): toggleDefault = fallback
    default: break
    }
    return FieldInputs(
      draft: draft(field), focus: $editing, focusKey: field.key, justSaved: editor.justSaved,
      submit: { commit(field.key) },
      isOn: immediate(field, default: String(toggleDefault)).isTrue,
      choice: immediate(field),
      number: numberDraft(field), step: { _ in commit(field.key) },
      date: dateBinding(field),
      selection: selection(field),
      events: eventBinding(field),
      stored: values[field.key] ?? "",
      // The manifest's placeholder still wins once nothing is stored: it is the
      // field-specific hint, and "Not set" says less than "ngrok authtoken".
      secret: SecretInputs(
        presence: editor.secretField(fallback: placeholder),
        reveal: { await editor.reveal() }, forget: { editor.forget() }))
  }

  // MARK: - Values

  /// A binding onto the draft alone. Nothing reaches the store until `commit`.
  private func draft(_ field: FieldDescriptor) -> Binding<String> {
    let editor = form.editor(field)
    return Binding(get: { editor.draft }, set: { editor.draft = $0 })
  }

  /// A number field's draft as a number.
  ///
  /// A field with nothing stored shows 0 and holds the empty string, and it must go on
  /// holding it until somebody types: setting a number equal to the one shown is not an
  /// edit, so clicking into the field and away does not write 0 over "not set". The range is
  /// not clamped here; a number outside it is refused with a reason under the field
  /// (`ServiceFormLayout.validationFailure`), as the store refuses one for a setting.
  private func numberDraft(_ field: FieldDescriptor) -> Binding<Int> {
    let editor = form.editor(field)
    return Binding(
      get: { Int(editor.draft) ?? 0 },
      set: { newValue in
        guard newValue != (Int(editor.draft) ?? 0) else { return }
        editor.draft = String(newValue)
      }
    )
  }

  /// A binding that commits as it changes, for controls where a change IS a decision:
  /// a switch, a picker, a checkbox, a date.
  private func immediate(_ field: FieldDescriptor, default fallback: String = "")
    -> Binding<String>
  {
    Binding(
      get: { values[field.key] ?? fallback },
      set: { choose($0, for: field) }
    )
  }

  private func dateBinding(_ field: FieldDescriptor) -> Binding<Date> {
    Binding(
      get: {
        // ISO 8601, because a date in a settings store crosses process boundaries and
        // a locale-formatted one would parse differently on another Mac.
        guard let raw = values[field.key], let date = ISO8601DateFormatter().date(from: raw)
        else { return Date() }
        return date
      },
      set: { choose(ISO8601DateFormatter().string(from: $0), for: field) }
    )
  }

  /// An event subscription's stored comma-separated form, as the picker's value.
  ///
  /// Written straight through on every change, like a multi-select's ticks: this sheet saves
  /// as you go, and an events picker that waited for a Done would be the one control on the
  /// form that did.
  private func eventBinding(_ field: FieldDescriptor) -> Binding<EventSubscription> {
    Binding(
      get: { EventSubscription(settingValue: values[field.key] ?? "") },
      set: { choose($0.settingValue, for: field) }
    )
  }

  /// A multi-select's chosen options as a set, stored as one comma-separated value and
  /// committed as it changes: a tick is a finished decision.
  private func selection(_ field: FieldDescriptor) -> Binding<Set<String>> {
    Binding(
      get: { ServiceFormLayout.selected(field, values: values) },
      set: { choose($0.sorted().joined(separator: ","), for: field) }
    )
  }

  // MARK: - Committing

  private func commit(_ key: String) {
    Task { await form.commit(key) }
  }

  private func choose(_ value: String, for field: FieldDescriptor) {
    Task { await form.choose(value, for: field.key) }
  }

  /// Renders the Markdown subset a manifest may use, falling back to the literal text.
  ///
  /// Failing back rather than throwing matters for a third-party manifest: a malformed link
  /// should show as the characters someone typed, not blank out the paragraph explaining how
  /// to configure the thing.
  private func markdown(_ text: String) -> AttributedString {
    (try? AttributedString(markdown: text)) ?? AttributedString(text)
  }
}

extension Binding where Value == String {
  /// A string binding viewed as a toggle, since manifest values are stored as text.
  fileprivate var isTrue: Binding<Bool> {
    Binding<Bool>(
      get: { wrappedValue == "true" },
      set: { wrappedValue = $0 ? "true" : "false" }
    )
  }
}
