//  ConversationPicker
//  Choosing existing conversations from a live-filtered list: one, or several by tick box.
//
//  The scheduling sheet chooses one and the access-token sheet ticks several, from the same
//  list read the same way (`ConversationPickerModel`), labeled the same way (`ConversationLabel`)
//  and saying the same thing when there is nothing to show (`ConversationPickerContent`).
//
//  A LIVE-FILTERED LIST rather than a search box feeding a pop-up menu. The menu version made
//  you type, then open a separate control to find out what you had typed: the results were
//  hidden behind a click, so the search box could not tell you it had narrowed to one thing,
//  or to nothing. Results are on screen as you type, the most recent conversations are there
//  before you type at all, and in single selection the arrow keys move through them without
//  leaving the field.
//
//  A one-to-one conversation shows the address after the name, in secondary color, because a
//  name is the friendly answer and the address is the true one.

import BlueBubblesAppCore
import SwiftUI

/// What a `ConversationPicker` writes: one conversation's GUID, or a set of them.
enum ConversationSelection {
  /// One conversation, or nil for none.
  case single(Binding<String?>)
  /// Any number, each by tick box.
  case ticked(Binding<Set<String>>)
}

struct ConversationPicker: View {

  @Bindable var picker: ConversationPickerModel
  let selection: ConversationSelection
  /// Reads again when the server comes up or goes down, for the reason `View.reloads` gives.
  let isServerRunning: Bool

  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    // Decided ONCE per render and handed to the pieces that need it, rather than recomputed
    // by each of them.
    let content = picker.content
    VStack(alignment: .leading, spacing: 8) {
      searchField
      resultsList(content)
      selectionSummary
    }
    .task(id: isServerRunning) { await picker.load() }
  }

  // MARK: - Searching

  /// The app's one search box. In single selection it is focused on open, because the
  /// conversation is the first thing the sheet asks for, and the arrow keys are bound on the
  /// FIELD rather than on the list: the field is what holds focus, so a key handler on the
  /// list would only fire once someone had already clicked into it.
  @ViewBuilder private var searchField: some View {
    switch selection {
    case .single(let selected):
      SearchField(
        "Search conversations", text: $picker.search, focusesOnAppear: true,
        onMove: { move(by: $0, selected) }
      )
      .onSubmit {
        // Return takes the top hit when nothing is chosen yet. It is otherwise the sheet's
        // default action, which is what someone finishing the form expects it to be.
        if selected.wrappedValue == nil, let first = picker.filtered.first {
          selected.wrappedValue = first.guid
        }
      }
    case .ticked:
      SearchField("Search conversations", text: $picker.search)
    }
  }

  /// Moves a single selection without leaving the search field. The rule answers rather than
  /// writing (`ChatPickerNavigation`); the write is here.
  private func move(by offset: Int, _ selected: Binding<String?>) -> KeyPress.Result {
    guard let moved = picker.selection(movedBy: offset, from: selected.wrappedValue) else {
      return .ignored
    }
    selected.wrappedValue = moved
    return .handled
  }

  // MARK: - The list

  private func resultsList(_ content: ConversationPickerContent) -> some View {
    ScrollViewReader { proxy in
      ScrollView {
        switch content {
        case .results(let choices):
          LazyVStack(spacing: 0) {
            ForEach(choices) { choice in
              row(for: choice).id(choice.guid)
            }
          }
          .padding(ConversationRow.inset)
        default:
          emptyResults(content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        }
      }
      .frame(height: Self.height(showing: content))
      .contentSurface(cornerRadius: SettingsMetrics.fieldCornerRadius)
      // Follows an arrow-key move out of view. Without this, holding the down arrow walks
      // the selection past the bottom of a box that never scrolls.
      .onChange(of: singleSelection) { _, guid in
        guard let guid else { return }
        // Nil under Reduce Motion, which still scrolls: it just arrives rather than travels.
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
          proxy.scrollTo(guid, anchor: .center)
        }
      }
    }
  }

  @ViewBuilder
  private func row(for choice: ConversationChoice) -> some View {
    switch selection {
    case .single(let selected):
      ConversationRow(label: choice.label, isSelected: choice.guid == selected.wrappedValue) {
        selected.wrappedValue = choice.guid
      }
    case .ticked(let ticked):
      Toggle(isOn: Binding(contains: choice.guid, in: ticked)) {
        ConversationRowLabel(label: choice.label)
      }
      .toggleStyle(.checkbox)
      .padding(.horizontal, 8)
      .frame(maxWidth: .infinity, minHeight: Self.rowHeight, alignment: .leading)
    }
  }

  private var singleSelection: String? {
    guard case .single(let selected) = selection else { return nil }
    return selected.wrappedValue
  }

  /// Sized to the results, up to six rows.
  ///
  /// A fixed-height box would be mostly empty space on a search that narrowed to one hit, and
  /// both sheets have sections under this that a tall empty box pushes off screen.
  private static func height(showing content: ConversationPickerContent) -> CGFloat {
    let rows: Int
    if case .results(let choices) = content { rows = max(choices.count, 1) } else { rows = 1 }
    return CGFloat(min(rows, maximumRows)) * rowHeight + 4
  }

  private static let rowHeight: CGFloat = 26
  private static let maximumRows = 6

  @ViewBuilder
  private func emptyResults(_ content: ConversationPickerContent) -> some View {
    switch content {
    case .failed(let failure):
      ErrorLine(failure)
    case .waitingForDatabase:
      Label("Waiting for the message database.", systemImage: "clock")
        .font(.callout)
        .foregroundStyle(.secondary)
    case .loading:
      HStack(spacing: 8) {
        ProgressView().controlSize(.small)
        Text("Loading conversations…")
      }
      .font(.callout)
      .foregroundStyle(.secondary)
    case .noConversations:
      Label("No conversations were found on this Mac.", systemImage: "info.circle")
        .font(.callout)
        .foregroundStyle(.secondary)
    case .noMatch(let query):
      Label("No conversation matches “\(query)”.", systemImage: "magnifyingglass")
        .font(.callout)
        .foregroundStyle(.secondary)
    case .results:
      // Drawn by `resultsList`; never reaches here.
      EmptyView()
    }
  }

  // MARK: - What is chosen

  /// In single selection, what is chosen, kept on screen even when the search has filtered it
  /// out: otherwise typing a new search makes the selection invisible while the sheet's
  /// confirm button stays enabled. A tick-box list says its own count, in the caller's words.
  @ViewBuilder
  private var selectionSummary: some View {
    if case .single(let selected) = selection,
      let chosen = picker.choice(for: selected.wrappedValue)
    {
      HStack(spacing: 6) {
        Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
          .accessibilityHidden(true)
        Text(chosen.label.name)
        if let address = chosen.label.address {
          Text(address).foregroundStyle(.secondary)
        }
        Spacer(minLength: 8)
        Button("Clear") { selected.wrappedValue = nil }
          .buttonStyle(.link)
      }
      .font(.callout)
      .lineLimit(1)
    }
  }
}

/// A conversation's name, and the address behind it in secondary color.
private struct ConversationRowLabel: View {

  let label: ConversationLabel

  var body: some View {
    HStack(spacing: 8) {
      Text(label.name)
        .lineLimit(1)
      if let address = label.address {
        // Truncates before the name does: the name is what identifies the row.
        Text(address)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .layoutPriority(-1)
      }
    }
  }
}

/// One conversation in a single-selection list.
///
/// Its own view for the hover state: `@State` per row is what makes hover a row-local fact
/// rather than one more piece of the sheet's state that every keystroke would invalidate.
private struct ConversationRow: View {

  let label: ConversationLabel
  let isSelected: Bool
  let select: () -> Void

  /// How far the rows sit inside the results box. The row's highlight takes this off the row
  /// radius, so its corners stay concentric with the box's rather than bulging past them.
  static let inset: CGFloat = 2

  @State private var isHovering = false

  var body: some View {
    Button(action: select) {
      HStack(spacing: 8) {
        // Always laid out, invisible when unselected: a checkmark that appears and
        // disappears would shift every name in the list sideways as you arrow down.
        Image(systemName: "checkmark")
          .font(.caption.weight(.bold))
          .foregroundStyle(.tint)
          .opacity(isSelected ? 1 : 0)
          .frame(width: 12)
          .accessibilityHidden(true)

        ConversationRowLabel(label: label)

        Spacer(minLength: 0)
      }
      .padding(.horizontal, 8)
      .frame(height: 26)
      // The whole row, not just the text, is the click target.
      .contentShape(Rectangle())
      .background(
        background,
        in: RoundedRectangle(cornerRadius: SettingsMetrics.rowCornerRadius - Self.inset))
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
    .onHover { isHovering = $0 }
  }

  private var background: AnyShapeStyle {
    if isSelected { return AnyShapeStyle(.tint.opacity(0.18)) }
    if isHovering { return AnyShapeStyle(.quaternary.opacity(0.5)) }
    return AnyShapeStyle(.clear)
  }
}
