//  SettingControls
//  The controls a generated settings row can draw, one view each.
//
//  Each control is handed a binding and a commit and knows nothing else: the row decides WHEN
//  to write (`SettingRowState`), the control only how to ask. Built inline in the row, a
//  change to how a number is edited was a change inside the view that also owns reading,
//  following, committing and the Keychain. The secure field is `SecretField`, shared with
//  the service form.
//
//  Text is edited as a draft and committed on Return or focus loss, never per keystroke;
//  see `SettingRow`. A switch, a picker and a stepper click are finished decisions and
//  commit at once.

import AppKit
import BBSettings
import BlueBubblesAppCore
import SwiftUI
import UniformTypeIdentifiers

/// A checkmark for a moment after a write lands.
///
/// Commit-on-blur has one weakness a per-keystroke write does not: the moment of saving is
/// invisible, so "did that stick?" has no answer. This is that answer.
struct SavedIndicator: View {
  let isVisible: Bool

  var body: some View {
    Image(systemName: "checkmark.circle.fill")
      .foregroundStyle(StatusTone.good.tint)
      .opacity(isVisible ? 1 : 0)
      .animation(.easeInOut(duration: 0.2), value: isVisible)
      .accessibilityHidden(!isVisible)
      .accessibilityLabel("Saved")
  }
}

struct SettingToggleControl: View {
  @Binding var isOn: Bool

  var body: some View {
    Toggle("", isOn: $isOn)
      .toggleStyle(.switch)
  }
}

struct SettingTextControl: View {
  @Binding var text: String
  /// The field's hint while it is empty. A manifest field names one ("ngrok authtoken");
  /// a settings row has none.
  var placeholder = ""
  let focus: FocusState<String?>.Binding
  let focusKey: String
  let onSubmit: () -> Void
  let justSaved: Bool

  var body: some View {
    HStack(spacing: 6) {
      TextField(placeholder, text: $text)
        .textFieldStyle(.roundedBorder)
        .controlSize(.large)
        .focused(focus, equals: focusKey)
        .onSubmit(onSubmit)
      SavedIndicator(isVisible: justSaved)
    }
  }
}

struct SettingNumberControl: View {
  @Binding var value: Int
  let range: ClosedRange<Int>?
  let focus: FocusState<String?>.Binding
  let focusKey: String
  let onSubmit: () -> Void
  /// A stepper click, which commits at once: a click is a finished decision, where a
  /// keystroke is a letter of one.
  let onStep: (Int) -> Void
  let justSaved: Bool

  var body: some View {
    HStack(spacing: 8) {
      Spacer(minLength: 0)
      // Before the field: it keeps its space while hidden, and after the stepper that space
      // would hold the row off the edge every other control lines up on.
      SavedIndicator(isVisible: justSaved)
      // No grouping separator. Most of these are ports, and "1,234" is not a port: it is
      // the number written for reading, in a field that is for typing. A count or a limit
      // loses nothing by it, and nothing here is long enough to need the help.
      TextField("", value: $value, format: .number.grouping(.never))
        .textFieldStyle(.roundedBorder)
        .controlSize(.large)
        .frame(width: 120)
        .focused(focus, equals: focusKey)
        .onSubmit(onSubmit)
      // Alongside the field, and only when the setting declares a range to bound it.
      if let range {
        Stepper(
          "",
          value: Binding(
            get: { value },
            set: {
              value = $0
              onStep($0)
            }
          ),
          in: range
        )
        .labelsHidden()
      }
    }
  }
}

struct SettingPickerControl: View {
  @Binding var selection: String
  let options: [SettingPresentation.Option]

  var body: some View {
    Picker("", selection: $selection) {
      ForEach(options, id: \.value) { option in
        Text(option.label).tag(option.value)
      }
    }
    .labelsHidden()
    .controlSize(.large)
    .frame(maxWidth: 240, alignment: .trailing)
  }
}

/// A control whose options depend on THIS machine, so it cannot be generated from a static
/// declaration.
///
/// Exhaustive over `CustomSettingControl`, so a control added there does not compile until
/// it is drawn here. The `nil` arm is for a setting declared `.custom` with no control
/// written yet: it renders read-only rather than blank, so a setting that lost its view is
/// visible rather than silently gone, and `CustomSettingControlTests` fails so it does not
/// stay that way.
struct SettingCustomControl: View {
  let setting: AnySetting
  /// For the connection-method row, which reads the method's needs and opens its form.
  let model: AppModel
  /// What the row shows as the value, already rendered.
  let selection: String
  let onChange: (String) -> Void

  var body: some View {
    switch CustomSettingControl(key: setting.key) {
    case .connectionMethod:
      ConnectionMethodRow(setting: setting, model: model)
    case .bindAddress:
      NetworkAddressPicker(
        label: setting.presentation.label,
        help: setting.presentation.help,
        selection: selection,
        choices: NetworkAddressChoices.bind(),
        onChange: onChange
      )
    case nil:
      SettingsRow(title: setting.presentation.label, help: setting.presentation.help) {
        Text(selection).foregroundStyle(.secondary)
      }
    }
  }
}

/// A path: typed like any text field, or filled from a panel by Choose…, which then commits
/// as Return would. The same control on a settings row and on a service's form; the form drew
/// a Choose… button over a label it could not edit, and the settings row a bare text field.
struct SettingPathControl: View {
  @Binding var text: String
  var fieldLabel = ""
  var fieldHint = ""
  let focus: FocusState<String?>.Binding
  let focusKey: String
  let onSubmit: () -> Void
  let justSaved: Bool
  /// What the panel offers, when not empty: only files with one of these extensions.
  var fileExtensions: [String] = []

  var body: some View {
    HStack(spacing: 8) {
      SettingTextControl(
        text: $text, placeholder: "Not set", focus: focus, focusKey: focusKey,
        onSubmit: onSubmit, justSaved: justSaved
      )
      .accessibilityLabel(fieldLabel)
      .accessibilityHint(fieldHint)
      Button("Choose…") { choose() }
    }
  }

  /// Puts the chosen path in the draft and commits it, so a refused one is said under the
  /// field like a typed one.
  private func choose() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.allowsMultipleSelection = false
    let types = fileExtensions.compactMap { UTType(filenameExtension: $0) }
    if types.isEmpty {
      panel.canChooseDirectories = true
    } else {
      panel.canChooseDirectories = false
      panel.allowedContentTypes = types
    }
    guard panel.runModal() == .OK, let url = panel.url else { return }
    text = url.path
    onSubmit()
  }
}

/// What a row hands `FieldControlView`: the field's draft and commit points, and a binding
/// for whichever kind of value its control edits. A row fills in the ones its declarations
/// can produce; the rest are never read.
struct FieldInputs {
  /// The row's label and help text, for composite controls (`SecretField`, `SettingPathControl`)
  /// that name their own primary field so sibling buttons keep their own accessibility labels.
  var label = ""
  var help: String?
  /// The text a drafting control holds; nothing reaches the store until `submit`.
  var draft: Binding<String>
  let focus: FocusState<String?>.Binding
  let focusKey: String
  let justSaved: Bool
  /// Commits the draft.
  let submit: () -> Void
  var isOn: Binding<Bool> = .constant(false)
  var choice: Binding<String> = .constant("")
  var number: Binding<Int> = .constant(0)
  /// A stepper click, which commits at once.
  var step: (Int) -> Void = { _ in }
  var date: Binding<Date> = .constant(.distantPast)
  var selection: Binding<Set<String>> = .constant([])
  var events: Binding<EventSubscription> = .constant(EventSubscription())
  /// What a read-only row shows.
  var stored = ""
  var secret: SecretInputs?
}

/// What a secret field needs beyond its draft; see `SecretField`.
struct SecretInputs {
  let presence: SecretFieldState
  let reveal: () async -> Bool
  let forget: () -> Void
  var generator: SecretGenerator?
}

/// Every generated control, drawn from one vocabulary (`FieldControl`) for the settings row
/// and the service form alike, so a kind is added here once and looks the same on both.
struct FieldControlView: View {
  let control: FieldControl
  let inputs: FieldInputs

  var body: some View {
    switch control {
    case .toggle:
      SettingToggleControl(isOn: inputs.isOn)

    case .readOnly:
      // Selectable and copyable, but not a field. The affordance is the point: a text field
      // invites typing, and typing here is never what someone means to do.
      CopyableValue(inputs.stored)

    case .text(let placeholder):
      SettingTextControl(
        text: inputs.draft, placeholder: placeholder, focus: inputs.focus,
        focusKey: inputs.focusKey, onSubmit: inputs.submit, justSaved: inputs.justSaved)

    case .decimal:
      SettingTextControl(
        text: inputs.draft, focus: inputs.focus, focusKey: inputs.focusKey,
        onSubmit: inputs.submit, justSaved: inputs.justSaved)

    case .secret:
      if let secret = inputs.secret {
        // Revealable rather than write-only. A user checking whether the token they
        // configured matches the one in their phone has no other way to find out, and hiding
        // it does not protect against anyone who is already sitting at the unlocked machine.
        SecretField(
          presence: secret.presence, fieldLabel: inputs.label, fieldHint: inputs.help ?? "",
          text: inputs.draft, focus: inputs.focus, focusKey: inputs.focusKey,
          onSubmit: inputs.submit, reveal: secret.reveal, forget: secret.forget,
          generator: secret.generator
        ) {
          SavedIndicator(isVisible: inputs.justSaved)
        }
      }

    case .number(let range):
      SettingNumberControl(
        value: inputs.number, range: range, focus: inputs.focus, focusKey: inputs.focusKey,
        onSubmit: inputs.submit, onStep: inputs.step, justSaved: inputs.justSaved)

    case .picker(let options):
      SettingPickerControl(selection: inputs.choice, options: options)

    case .date:
      DatePicker("", selection: inputs.date, displayedComponents: [.date])
        .controlSize(.large)

    case .path(let fileExtensions):
      SettingPathControl(
        text: inputs.draft, fieldLabel: inputs.label, fieldHint: inputs.help ?? "",
        focus: inputs.focus, focusKey: inputs.focusKey, onSubmit: inputs.submit,
        justSaved: inputs.justSaved, fileExtensions: fileExtensions)

    case .paragraph:
      // No Return to commit here (Return is a newline in a text editor) so focus loss and
      // leaving the page are the commit points.
      TextEditor(text: inputs.draft)
        .frame(minHeight: 96)
        .font(.body)
        .scrollContentBackground(.hidden)
        .padding(6)
        .contentSurface(cornerRadius: SettingsMetrics.fieldCornerRadius)
        .focused(inputs.focus, equals: inputs.focusKey)

    case .multiSelect(let options):
      VStack(alignment: .leading, spacing: 8) {
        ForEach(options, id: \.value) { option in
          Toggle(option.label, isOn: Binding(contains: option.value, in: inputs.selection))
            .toggleStyle(.checkbox)
        }
      }

    // The SAME picker the webhook editor uses, not a second vocabulary for the same events.
    case .eventSubscription:
      EventSubscriptionPicker(
        subscription: inputs.events,
        emptyWarning: "Nothing is published to the topic while no event is selected.")

    // A bespoke row lays itself out; see `SettingRow`.
    case .custom:
      EmptyView()
    }
  }
}
