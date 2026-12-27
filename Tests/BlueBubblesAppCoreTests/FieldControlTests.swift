//  FieldControlTests
//  Both declarations of a field map into the one vocabulary the renderer draws.
//
//  The settings row and the service form drew from two vocabularies that had drifted: a
//  `.path` was a text field on one and a Choose… button over a label on the other. Each kind
//  now maps into `FieldControl`, and these hold the mapping, so a kind added to either
//  declaration is decided here and drawn the same way on both screens.

import BBServiceKit
import BBSettings
import BlueBubblesAppCore
import Testing

@Suite("Field controls")
struct FieldControlTests {

  private static let options = [SettingPresentation.Option(value: "a", label: "A")]

  @Test("Every settings control has its control in the shared vocabulary")
  func settingControls() {
    #expect(FieldControl(.toggle) == .toggle)
    #expect(FieldControl(.textField) == .text(placeholder: ""))
    #expect(FieldControl(.secureField) == .secret)
    #expect(FieldControl(.number(range: 1...9)) == .number(range: 1...9))
    #expect(FieldControl(.picker(options: Self.options)) == .picker(Self.options))
    #expect(FieldControl(.path()) == .path(fileExtensions: []))
    #expect(
      FieldControl(.path(fileExtensions: ["html", "htm"]))
        == .path(fileExtensions: ["html", "htm"]))
    #expect(FieldControl(.readOnly) == .readOnly)
    #expect(FieldControl(.custom) == .custom)
  }

  @Test("Every manifest field kind has its control, a secret text field being a secret")
  func manifestKinds() {
    let fieldOptions = [FieldOption(value: "a", label: "A")]
    #expect(FieldControl(.toggle(default: true), isSecret: false) == .toggle)
    #expect(
      FieldControl(.text(placeholder: "Token"), isSecret: false) == .text(placeholder: "Token"))
    #expect(FieldControl(.text(placeholder: nil), isSecret: false) == .text(placeholder: ""))
    #expect(FieldControl(.text(placeholder: "Token"), isSecret: true) == .secret)
    #expect(FieldControl(.url, isSecret: false) == .text(placeholder: "https://…"))
    #expect(FieldControl(.url, isSecret: true) == .secret)
    #expect(FieldControl(.number(range: 1...9), isSecret: false) == .number(range: 1...9))
    #expect(FieldControl(.decimal(range: nil), isSecret: false) == .decimal)
    #expect(FieldControl(.date, isSecret: false) == .date)
    #expect(FieldControl(.select(options: fieldOptions), isSecret: false) == .picker(Self.options))
    #expect(FieldControl(.path, isSecret: false) == .path(fileExtensions: []))
    #expect(FieldControl(.paragraph, isSecret: true) == .paragraph, "PEM text is a paragraph")
    #expect(
      FieldControl(.multiSelect(options: fieldOptions), isSecret: false)
        == .multiSelect(Self.options))
    #expect(FieldControl(.eventSubscription, isSecret: false) == .eventSubscription)
  }

  @Test("A path is the same control whichever screen declares it")
  func pathIsOneControl() {
    // The divergence this vocabulary closed: one screen's path was free text, the other's a
    // button over a label. Both are `.path` now, which `SettingPathControl` draws as both.
    #expect(FieldControl(.path()) == FieldControl(.path, isSecret: false))
  }

  @Test("Only the controls that need the width take a wide row")
  func wideRows() {
    let wide: [FieldControl] = [.paragraph, .multiSelect(Self.options), .eventSubscription]
    let narrow: [FieldControl] = [
      .toggle, .text(placeholder: ""), .secret, .number(range: nil), .decimal,
      .picker(Self.options), .date, .path(fileExtensions: []), .readOnly, .custom,
    ]
    let wideRows = wide.filter(\.isWide)
    let narrowRows = narrow.filter { !$0.isWide }
    #expect(wideRows == wide)
    #expect(narrowRows == narrow)
  }

  @Test("Composite controls with named buttons opt out of container-level accessibility labels")
  func namedSubcontrols() {
    let selfLabeled: [FieldControl] = [.secret, .path(fileExtensions: []), .readOnly]
    let rowLabeled: [FieldControl] = [
      .toggle, .text(placeholder: ""), .number(range: nil), .decimal,
      .picker(Self.options), .date, .paragraph, .multiSelect(Self.options), .eventSubscription,
      .custom,
    ]
    let selfLabeledRows = selfLabeled.filter(\.hasNamedSubcontrols)
    let rowLabeledRows = rowLabeled.filter { !$0.hasNamedSubcontrols }
    #expect(selfLabeledRows == selfLabeled)
    #expect(rowLabeledRows == rowLabeled)
  }
}
