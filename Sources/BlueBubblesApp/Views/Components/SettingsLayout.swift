//  SettingsLayout
//  The shape every settings surface shares.
//
//  Both settings screens were `Form(.grouped)`, which is dense by design: it is built for
//  fitting many rows into a small inspector. This app is a full window whose settings are read
//  once during setup and then rarely, and where a row often needs a sentence of explanation
//  next to it. Density was working against both: the help text ran as a gray line squeezed
//  under a control, with nowhere to put a sentence.
//
//  So: sections as cards on `contentSurface`, generous rhythm, and one component set used by BOTH the core
//  settings screen and a plugin's manifest-rendered form. That last part is the constraint
//  that matters: if plugin configuration looked visibly cheaper than first-party
//  configuration, the model would be lying about them being the same kind of thing.
//
//  Measurements are stated once, in `SettingsMetrics`, rather than repeated at call sites, so
//  "less compact" stays a property of the app rather than of whichever view was edited most
//  recently.
//
//  See `docs/agents/architecture.md`.

import BlueBubblesAppCore
import SwiftUI

/// What every page looks like, whether or not it scrolls: a centered column, capped and
/// padded.
///
/// Extracted because there are two page SHAPES and there must not be two spellings of the
/// layout. Nearly every page scrolls a stack of cards (`SettingsPage`); a page built around a
/// `Table` cannot, because a table in a scroll view has no height of its own and gives up the
/// row recycling that makes a long list cheap (`TablePage`). Both are the same column.
///
/// It paints NO background: which one is right differs between the two, and getting that
/// wrong is not cosmetic — see `TablePage`.
private struct PageFrame<Content: View>: View {
  /// Whether the column takes all the height it is offered, for a page whose content scrolls
  /// itself rather than scrolling with the page.
  var fillsHeight: Bool = false
  private let content: Content

  init(fillsHeight: Bool = false, @ViewBuilder content: () -> Content) {
    self.fillsHeight = fillsHeight
    self.content = content()
  }

  var body: some View {
    content
      // One width for every page, so the column does not step sideways between pages;
      // see `SettingsMetrics.maximumPageWidth`.
      .frame(
        maxWidth: SettingsMetrics.maximumPageWidth,
        maxHeight: fillsHeight ? .infinity : nil, alignment: .leading
      )
      .padding(SettingsMetrics.pagePadding)
      // Centered rather than left-aligned: a column pinned to the left of a wide window
      // leaves a large empty area that reads as a rendering fault.
      .frame(maxWidth: .infinity)
  }
}

/// A settings screen: centered, padded, and scrollable.
struct SettingsPage<Content: View>: View {
  /// Built with the page's scroll proxy in hand, so a tile at the top can bring the card that
  /// explains it into view (`proxy.scrollTo`). Most pages ignore the proxy.
  private let content: (ScrollViewProxy) -> Content

  init(@ViewBuilder content: @escaping () -> Content) {
    self.content = { _ in content() }
  }

  init(@ViewBuilder scrolling content: @escaping (ScrollViewProxy) -> Content) {
    self.content = content
  }

  var body: some View {
    // The scroll view is what paints the window background behind the content, which is why
    // this shape needs no background of its own and `TablePage` does.
    ScrollViewReader { proxy in
      ScrollView {
        PageFrame {
          VStack(alignment: .leading, spacing: SettingsMetrics.sectionSpacing) {
            content(proxy)
          }
        }
      }
    }
  }
}

/// A page whose content scrolls ITSELF: a `Table`, filling the height it is given.
///
/// The same centered column as `SettingsPage`, without the scroll view, and with the one thing
/// the scroll view was silently providing: **a background**.
///
/// That omission is worth stating, because the symptom pointed somewhere else entirely. With
/// nothing painted behind it, the detail column is a transparent hole: the card's fill is
/// laid over the desktop instead of over the window, and the SIDEBAR, whose material samples
/// the same backdrop, is tinted by it, and only while the window sits at the top of the
/// screen, where the thing behind it happens to be blue. Nothing in the app is that color.
struct TablePage<Content: View>: View {
  private let content: Content

  init(@ViewBuilder content: () -> Content) {
    self.content = content()
  }

  var body: some View {
    PageFrame(fillsHeight: true) { content }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      // What the scroll views elsewhere paint, so the page reads the same as its neighbors.
      .background(Color(nsColor: .windowBackgroundColor))
  }
}

/// A titled group of rows on a card.
struct SettingsSection<Content: View, Trailing: View>: View {
  let title: String
  var subtitle: String?
  /// What sits at the header's trailing edge: a count, a tag, a button. A `ViewBuilder`
  /// rather than an erased view, so a caller writes the view and its condition in place
  /// and nothing is boxed.
  private let trailing: Trailing
  private let content: Content

  /// Written as two trailing closures (`SettingsSection("Title") { rows } trailing: { tag }`)
  /// the way `Label` takes its title and icon.
  init(
    _ title: String,
    subtitle: String? = nil,
    @ViewBuilder content: () -> Content,
    @ViewBuilder trailing: () -> Trailing
  ) {
    self.title = title
    self.subtitle = subtitle
    self.content = content()
    self.trailing = trailing()
  }

  init(
    _ title: String,
    subtitle: String? = nil,
    @ViewBuilder content: () -> Content
  ) where Trailing == EmptyView {
    self.title = title
    self.subtitle = subtitle
    self.trailing = EmptyView()
    self.content = content()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      // The header sits OUTSIDE the card, as macOS Settings does: it groups the card
      // rather than being the card's first row, which is what lets the card itself be
      // uniform rows with nothing competing at the top.
      HStack(alignment: .firstTextBaseline) {
        VStack(alignment: .leading, spacing: 2) {
          Text(title).font(.title3.weight(.semibold))
          if let subtitle {
            Text(subtitle)
              .font(.subheadline)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        Spacer()
        trailing
      }
      .padding(.horizontal, 4)

      VStack(alignment: .leading, spacing: 0) {
        content
      }
      .padding(SettingsMetrics.cardPadding)
      .frame(maxWidth: .infinity, alignment: .leading)
      .contentSurface(cornerRadius: SettingsMetrics.cardCornerRadius)
    }
  }
}

/// One row: a label and explanation on the left, its control on the right.
///
/// The two-column shape is what makes the help text readable. Stacked under a control it
/// competes with the next row's label; beside it, the explanation has somewhere to live and
/// the controls line up at the trailing edge. The control takes only the width it uses
/// (`SettingsRowSplit`), so no row has to say how wide its control is.
struct SettingsRow<Control: View>: View {
  /// Whether the row labels its control or the control labels its own primary element.
  ///
  /// `.accessibilityLabel` on a container propagates to every child inside it, overwriting
  /// explicit labels on buttons beside a field (Reveal, Generate, Copy, Choose…). A composite
  /// control that names its own primary field passes `.selfLabeled` so each button keeps its
  /// own name.
  enum ControlAccessibilityLabeling {
    case rowTitle
    case selfLabeled
  }

  let title: String
  var help: String?
  /// Extra lines under the row: a validation error, an advisory, a lock notice.
  var footnotes: [SettingsFootnote] = []
  var controlLabeling: ControlAccessibilityLabeling = .rowTitle
  private let control: Control

  init(
    title: String,
    help: String? = nil,
    footnotes: [SettingsFootnote] = [],
    controlLabeling: ControlAccessibilityLabeling = .rowTitle,
    @ViewBuilder control: () -> Control
  ) {
    self.title = title
    self.help = help
    self.footnotes = footnotes
    self.controlLabeling = controlLabeling
    self.control = control()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      SettingsRowSplit {
        VStack(alignment: .leading, spacing: 3) {
          Text(title).font(.body)
            .fixedSize(horizontal: false, vertical: true)
          if let help {
            Text(help)
              .font(.callout)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        // One view to the layout, however many the row was given.
        HStack(spacing: 8) {
          switch controlLabeling {
          case .rowTitle:
            control
              // The row knows the control's name and the control does not: almost every one
              // of these is a `Picker("", …)` or a `TextField` under `.labelsHidden()`, which
              // renders correctly and reads to VoiceOver as an unnamed text field. Naming it
              // here fixes every settings control in the app at once, rather than one
              // `.accessibilityLabel` per call site that the next row would forget.
              .accessibilityLabel(title)
              .accessibilityHint(help ?? "")
          case .selfLabeled:
            control
          }
        }
      }

      ForEach(footnotes) { note in note }
    }
    .padding(.vertical, SettingsMetrics.rowSpacing / 2)
  }
}

/// The words of a `SettingsRow` and its control, side by side.
///
/// A stack cannot divide this: it offers both sides the same width, and a control reserved a
/// column it cannot fill leaves its explanation wrapping in a strip half the row wide. This
/// asks the control what it uses and gives the words the rest (`SettingsRowWidths`). Takes
/// exactly two subviews.
private struct SettingsRowSplit: Layout {

  private struct Sizes {
    let words: CGSize
    let control: CGSize
    /// How far down each sits, so their first lines share a baseline.
    let wordsTop: CGFloat
    let controlTop: CGFloat
    var height: CGFloat { max(wordsTop + words.height, controlTop + control.height) }
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard subviews.count == 2 else { return .zero }
    let width =
      proposal.width
      ?? (subviews[0].sizeThatFits(.unspecified).width + SettingsRowWidths.spacing
        + SettingsMetrics.controlWidth)
    return CGSize(width: width, height: sizes(width: width, subviews: subviews).height)
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    guard subviews.count == 2 else { return }
    let sizes = sizes(width: bounds.width, subviews: subviews)
    subviews[0].place(
      at: CGPoint(x: bounds.minX, y: bounds.minY + sizes.wordsTop),
      proposal: ProposedViewSize(sizes.words))
    subviews[1].place(
      at: CGPoint(x: bounds.maxX - sizes.control.width, y: bounds.minY + sizes.controlTop),
      proposal: ProposedViewSize(sizes.control))
  }

  private func sizes(width: CGFloat, subviews: Subviews) -> Sizes {
    let limit = SettingsRowWidths.controlLimit(
      row: width, words: subviews[0].sizeThatFits(.unspecified).width,
      cap: SettingsMetrics.controlWidth)
    let control = subviews[1].dimensions(in: ProposedViewSize(width: limit, height: nil))
    let words = subviews[0].dimensions(
      in: ProposedViewSize(
        width: SettingsRowWidths.words(row: width, control: control.width), height: nil))
    let wordsBaseline = words[VerticalAlignment.firstTextBaseline]
    let controlBaseline = control[VerticalAlignment.firstTextBaseline]
    let baseline = max(wordsBaseline, controlBaseline)
    return Sizes(
      words: CGSize(width: words.width, height: words.height),
      control: CGSize(width: control.width, height: control.height),
      wordsTop: baseline - wordsBaseline, controlTop: baseline - controlBaseline)
  }
}

/// A row whose control needs the full width: a text editor, a list of checkboxes.
struct SettingsWideRow<Control: View>: View {
  let title: String
  var help: String?
  private let control: Control

  init(title: String, help: String? = nil, @ViewBuilder control: () -> Control) {
    self.title = title
    self.help = help
    self.control = control()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      VStack(alignment: .leading, spacing: 3) {
        Text(title).font(.body)
        if let help {
          Text(help).font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      control
        // Same reason as `SettingsRow`. A wide row's control is usually a text editor or a
        // list of checkboxes, which is if anything more confusing to meet unnamed.
        .accessibilityLabel(title)
        .accessibilityHint(help ?? "")
    }
    .padding(.vertical, SettingsMetrics.rowSpacing / 2)
  }
}

/// A line of secondary information attached to a row.
struct SettingsFootnote: View, Identifiable {

  /// What this note is about, and its identity in a list of them.
  ///
  /// A row shows at most one note of each kind, so the kind is what a `ForEach` keys on.
  /// Keyed by TEXT, which is what four of them did, two notes that happened to read the
  /// same collided: SwiftUI reports a duplicate id and renders one of them unpredictably.
  /// It could not happen with today's call sites, and that is exactly the invariant worth
  /// writing down rather than relying on.
  enum Kind: Hashable {
    /// The field holds something not yet written.
    case unsaved
    /// Set on the command line, in the config file, or by another field: not editable.
    case locked
    /// Required and empty.
    case required
    /// Advisory: a weak password, a surprising behavior. Never a gate.
    case advice
    /// The write was refused, or the read failed.
    case error
    /// Where a secret that has not been read lives, and how to read it.
    ///
    /// Its own kind rather than `.advice` or `.error`, because it can appear ALONGSIDE
    /// either: the password row can hold a rejected write and still need to say that the
    /// value behind the bullets is in the Keychain. Sharing a kind would make one of the
    /// two vanish, which is the collision this enum exists to prevent.
    case secret
    /// Anything else: a status line, an explanation, a count. The default, and the only
    /// kind that appears outside a list of footnotes.
    case status
  }

  let text: String
  var kind: Kind = .status
  var symbol: String?
  var tone: StatusTone = .informational

  // `nonisolated` because `View` is a main-actor protocol, so without it the `id` this
  // type inherits from it is main-actor too, and `Identifiable` does not promise that.
  // It reads one stored value and touches nothing else, so the isolation buys nothing.
  nonisolated var id: Kind { kind }

  var body: some View {
    Label {
      Text(text).fixedSize(horizontal: false, vertical: true)
    } icon: {
      if let symbol { Image(systemName: symbol) }
    }
    .font(.callout)
    .foregroundStyle(tone.tint)
  }
}

/// A hairline between rows, inset from the card's padding.
struct SettingsDivider: View {
  var body: some View {
    Divider().padding(.vertical, 2)
  }
}
