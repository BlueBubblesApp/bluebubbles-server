//  HomeStatusHeader
//  The top of Home: what the server is doing, the five things that decide whether it is
//  healthy, and how a client reaches it.
//
//  One card, because they are one question: "is it working, and what do I type?". A box
//  per answer makes the eye go along a row that mostly says "fine" to find the one that
//  does not. Here the state is the headline, the cells under it are read as a group, and a
//  cell that is not fine is the one with a colored symbol.
//
//  What the headline and each cell SAY is `HomeDashboard`'s; this draws them.

import BlueBubblesAppCore
import SwiftUI

struct HomeStatusHeader: View {

  let model: AppModel
  let rollup: HomeDashboard.ServiceRollup
  /// Whether the Services cell has anything to count yet; see `HomeView`.
  let showsServices: Bool
  /// To the minute; see `HomeDashboard.relative`.
  let now: Date
  /// Brings the Services card into view: the cell says a service needs attention, the card
  /// says which and why.
  let showServices: () -> Void

  var body: some View {
    ContentCard {
      HomeHeaderSplit {
        VStack(alignment: .leading, spacing: 22) {
          headline
          cells
        }
        // Drawn by the layout as a rule between the halves: upright when they are side by
        // side, level when they are stacked.
        Rectangle().fill(.separator)
        HomeConnectionSummary(model: model)
      }
    }
  }

  private var headline: some View {
    let headline = HomeDashboard.headline(
      phase: model.phase, stage: model.startupStage, uptime: model.metrics.snapshot?.uptime)
    let tone = model.phase.tone
    return HStack(alignment: .center, spacing: 14) {
      Group {
        if headline.isWorking {
          ProgressView()
        } else {
          ChangingSymbol(systemName: tone.symbol)
            .font(.largeTitle)
            .foregroundStyle(tone.tint)
        }
      }
      .frame(width: Self.symbolWidth)
      .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(headline.title)
          .font(.largeTitle.weight(.semibold))
          .lineLimit(1)
          .minimumScaleFactor(0.6)
        if let detail = headline.detail {
          Text(detail)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
    // One stop: "Running, up 3 hours", not a symbol and two texts.
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(.isHeader)
  }

  /// Wide enough for the large symbol and for the spinner that replaces it, so the title
  /// does not shift sideways when one becomes the other.
  private static let symbolWidth: CGFloat = 40

  private var cells: some View {
    let snapshot = model.metrics.snapshot
    let privateAPI = HomeDashboard.privateAPITile(
      model.privateAPIPresence, connected: connectedHelpers)
    let connection = HomeDashboard.connectionTile(model.connectionActivity)
    let unread = model.alerts.unreadCount
    return LazyVGrid(
      columns: [GridItem(.adaptive(minimum: 132), spacing: 18, alignment: .topLeading)],
      alignment: .leading, spacing: 18
    ) {
      HomeStatusCell(
        title: "Private API", value: privateAPI.value, detail: privateAPI.detail,
        tone: privateAPI.tone)
      HomeStatusCell(
        title: "Connection", value: connection.value, detail: connection.detail,
        tone: connection.tone)
      HomeStatusCell(
        title: "Services", value: showsServices ? rollup.headline.capitalizedFirst : "-",
        detail: showsServices ? rollup.detail : nil,
        tone: showsServices ? rollup.tone : nil,
        action: showServices)
      HomeStatusCell(
        title: "Clients", value: snapshot.map { $0.socketClients.formatted() } ?? "-",
        detail: snapshot?.lastClientActivity.map {
          "Active \(HomeDashboard.relative($0, to: now))"
        })
      HomeStatusCell(
        title: "Unread alerts", value: unread.formatted(),
        tone: unread > 0 ? .attention : nil)
    }
  }

  private var connectedHelpers: ConnectedHelpers {
    let state = model.serviceState.privateAPIState
    var helpers: ConnectedHelpers = []
    if state?.isMessagesHelperConnected == true { helpers.insert(.messages) }
    if state?.isFaceTimeHelperConnected == true { helpers.insert(.faceTime) }
    return helpers
  }
}

/// One of the header's cells: a name, what it is now, and a quieter line saying which or
/// since when.
private struct HomeStatusCell: View {
  let title: String
  let value: String
  var detail: String?
  /// Set for a cell that is a judgment (a helper disconnected, a service failing) and nil
  /// for one that is only a count. Never the only signal: the value says it in words.
  var tone: StatusTone?
  /// What pressing the cell does. Nil for a cell that is only a figure.
  var action: (() -> Void)?

  var body: some View {
    if let action {
      // Named for what it is, not what it does: VoiceOver reads the value it shows, and the
      // hint says what pressing it does.
      Button(action: action) { cell }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(spoken)
        .accessibilityHint("Shows the details below")
    } else {
      cell
        // One stop per cell, as a name and its value, so a rotor lands on the name.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(spoken)
    }
  }

  private var spoken: String { detail.map { "\(value), \($0)" } ?? value }

  private var cell: some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(title).font(.caption).foregroundStyle(.secondary)
      HStack(spacing: 5) {
        if let tone, tone != .informational {
          Image(systemName: tone.symbol)
            .font(.callout)
            .foregroundStyle(tone.tint)
        }
        Text(value).font(.headline).lineLimit(1).minimumScaleFactor(0.7)
          .rollsFigure(value)
      }
      if let detail {
        Text(detail)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(2)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .frame(maxWidth: .infinity, alignment: .topLeading)
    .contentShape(Rectangle())
  }
}

/// The header's two halves: side by side while both have room, stacked when they do not.
///
/// A layout rather than a choice between two stacks, so each half is ONE view at every
/// width: built twice, the connection half would hold two copies of its sheet state. Takes
/// exactly three subviews: the leading half, a rule, the trailing half.
private struct HomeHeaderSplit: Layout {
  /// The connection half: wide enough for a tunnel's address on one line beside its label.
  private static let trailingWidth: CGFloat = 430
  /// Below this the status cells drop to one column, and stacking the halves reads better.
  private static let minimumLeadingWidth: CGFloat = 300
  private static let spacing: CGFloat = 26
  private static let ruleThickness: CGFloat = 1

  private struct Frames {
    var leading: CGRect
    var rule: CGRect
    var trailing: CGRect
    var height: CGFloat { max(leading.maxY, trailing.maxY) }
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width =
      proposal.width
      ?? (Self.minimumLeadingWidth + Self.trailingWidth + 2 * Self.spacing + Self.ruleThickness)
    guard let frames = frames(width: width, subviews: subviews) else { return .zero }
    return CGSize(width: width, height: frames.height)
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    guard let frames = frames(width: bounds.width, subviews: subviews) else { return }
    for (subview, frame) in zip(subviews, [frames.leading, frames.rule, frames.trailing]) {
      subview.place(
        at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
        proposal: ProposedViewSize(frame.size))
    }
  }

  private func frames(width: CGFloat, subviews: Subviews) -> Frames? {
    guard subviews.count == 3 else { return nil }
    let gutter = 2 * Self.spacing + Self.ruleThickness
    let leadingWidth = width - Self.trailingWidth - gutter
    func height(_ index: Int, at width: CGFloat) -> CGFloat {
      subviews[index].sizeThatFits(ProposedViewSize(width: width, height: nil)).height
    }
    if leadingWidth >= Self.minimumLeadingWidth {
      let leading = height(0, at: leadingWidth)
      let trailing = height(2, at: Self.trailingWidth)
      let tallest = max(leading, trailing)
      return Frames(
        leading: CGRect(x: 0, y: 0, width: leadingWidth, height: leading),
        rule: CGRect(
          x: leadingWidth + Self.spacing, y: 0, width: Self.ruleThickness, height: tallest),
        trailing: CGRect(
          x: leadingWidth + gutter, y: 0, width: Self.trailingWidth, height: trailing))
    }
    let leading = height(0, at: width)
    let trailing = height(2, at: width)
    return Frames(
      leading: CGRect(x: 0, y: 0, width: width, height: leading),
      rule: CGRect(x: 0, y: leading + Self.spacing, width: width, height: Self.ruleThickness),
      trailing: CGRect(x: 0, y: leading + gutter, width: width, height: trailing))
  }
}
