//  FieldControl
//  What a generated form row draws, whichever declaration it came from.
//
//  Two declarations describe a field: a core setting's `SettingPresentation.Control`, and a
//  manifest field's `FieldKind`. Each had its own renderer (`SettingRow` and the service
//  form), and their vocabularies had drifted: a `.path` was a free text field on one screen
//  and a Choose… button over a label on the other. Both map here, into one vocabulary, and
//  `FieldControlView` (`SettingControls.swift`) draws it in one place, so a control kind is
//  added once and a field looks the same on both screens.
//
//  Off the view so the mapping can be asserted (`FieldControlTests`): touching a SwiftUI
//  `View` type from a test process traps.

import BBServiceKit
import BBSettings

package enum FieldControl: Equatable {
  /// A switch.
  case toggle
  /// One line of text, drafted and committed on Return or focus loss.
  case text(placeholder: String)
  /// A secret: bullets it did not read, and an eye that loads it; see `SecretField`.
  case secret
  case number(range: ClosedRange<Int>?)
  /// A decimal, typed as text; a manifest validates the range.
  case decimal
  case picker([SettingPresentation.Option])
  case date
  /// A path: a text field, with a Choose… button beside it that fills it from a panel, which
  /// offers only files with one of `fileExtensions` when there are any.
  case path(fileExtensions: [String])
  /// Selectable and copyable, but not a field.
  case readOnly
  /// Several lines of text.
  case paragraph
  /// Tick boxes over a fixed set of options, stored as one comma-separated value.
  case multiSelect([SettingPresentation.Option])
  /// The webhook editor's events picker; see `EventSubscriptionPicker`.
  case eventSubscription
  /// A bespoke control the row draws itself; see `CustomSettingControl`.
  case custom

  /// A core setting's control.
  package init(_ control: SettingPresentation.Control) {
    switch control {
    case .toggle: self = .toggle
    case .textField: self = .text(placeholder: "")
    case .secureField: self = .secret
    case .number(let range): self = .number(range: range)
    case .picker(let options): self = .picker(options)
    case .path(let fileExtensions): self = .path(fileExtensions: fileExtensions)
    case .readOnly: self = .readOnly
    case .custom: self = .custom
    }
  }

  /// A manifest field's control. A secret text or URL field is a secret; the manifest's
  /// placeholder is the hint either way.
  package init(_ kind: FieldKind, isSecret: Bool) {
    switch kind {
    case .toggle: self = .toggle
    case .text(let placeholder): self = isSecret ? .secret : .text(placeholder: placeholder ?? "")
    case .url: self = isSecret ? .secret : .text(placeholder: "https://…")
    case .number(let range): self = .number(range: range)
    case .decimal: self = .decimal
    case .date: self = .date
    case .select(let options): self = .picker(options.map(Self.option))
    case .path: self = .path(fileExtensions: [])
    // A secret paragraph (PEM text) is still a paragraph: its value is never read back into
    // the editor, which the field's footnote says; see `ServiceFormModel`.
    case .paragraph: self = .paragraph
    case .multiSelect(let options): self = .multiSelect(options.map(Self.option))
    case .eventSubscription: self = .eventSubscription
    }
  }

  /// Whether the control needs the row's whole width, with its label above it rather than
  /// beside it.
  package var isWide: Bool {
    switch self {
    case .paragraph, .multiSelect, .eventSubscription: true
    case .toggle, .text, .secret, .number, .decimal, .picker, .date, .path, .readOnly, .custom:
      false
    }
  }

  /// Whether the control contains its own labeled buttons alongside its primary value (such as
  /// Reveal, Generate, Choose…, or Copy).
  ///
  /// Applying `.accessibilityLabel` to a container replaces the accessibility label of every
  /// child inside it, turning those buttons into duplicates of the row's title. These controls
  /// name their own primary field instead so each button keeps its own label.
  package var hasNamedSubcontrols: Bool {
    switch self {
    case .secret, .path, .readOnly: true
    case .toggle, .text, .number, .decimal, .picker, .date, .paragraph, .multiSelect,
      .eventSubscription, .custom:
      false
    }
  }

  private static func option(_ option: FieldOption) -> SettingPresentation.Option {
    SettingPresentation.Option(value: option.value, label: option.label)
  }
}
