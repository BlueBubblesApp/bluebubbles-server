//  FeatureList
//  The list of iMessage features both feature cards draw: the Private API page's and the
//  subscription page's.
//
//  ONE COMPONENT for both because the two cards describe the same catalog, and a feature
//  that looked one way under Private API and another under Subscription would read as two
//  different things. Each card decides WHAT to list (`PrivateAPICapability.listing` and
//  `PrivateAPICapability.subscriptionListing`); this decides only how a row looks and where
//  a long list folds.

import BBPrivateAPICatalog
import SwiftUI

// MARK: - Collapsing

/// The list, cut to a readable length until asked for the rest.
///
/// Twenty-one features is a correct answer and a bad card: a settings page that opens with a
/// full screen of list buries the controls underneath it. So it shows a few and says how many
/// more there are.
///
/// The cut is a ROW COUNT rather than a height, so it survives a larger text size: a fixed
/// `maxHeight` would clip mid-word for anyone not using the default. Where to cut is decided
/// by `collapsed(toFeatures:)`, which is in `BBPrivateAPICatalog` because it has an edge case
/// worth a test and this target has none.
struct CollapsibleFeatureList: View {
  let entries: [FeatureListEntry]
  /// How many FEATURES to show collapsed. Headings are free: they are what makes the
  /// visible part make sense.
  var limit: Int = 6

  @State private var isExpanded = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 12) {
        ForEach(identifiedVisible) { row in
          switch row.entry {
          case .heading(let text, let isProminent):
            HeadingRow(text: text, isProminent: isProminent)
          case .feature(let capability, let availability):
            FeatureRow(capability: capability, availability: availability)
          case .separator:
            SettingsDivider()
          case .note(let text):
            Text(text)
              .font(.caption)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      // Only a collapsed list fades. Masking an expanded one would dim its last row for no
      // reason, and the fade is the signal that something is hidden.
      .mask(fadeMask)

      if hiddenCount > 0 || isExpanded {
        Button {
          // Nil under Reduce Motion: the rest of the list still appears, without the
          // unfold.
          withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { isExpanded.toggle() }
        } label: {
          Label(
            isExpanded ? "Show less" : "Show \(hiddenCount) more",
            systemImage: isExpanded ? "chevron.up" : "chevron.down"
          )
          .font(.subheadline.weight(.medium))
        }
        .buttonStyle(.link)
        .padding(.top, 12)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.vertical, 4)
  }

  private struct IdentifiedRow: Identifiable {
    let id: String
    let entry: FeatureListEntry
  }

  private var visible: [FeatureListEntry] {
    isExpanded ? entries : entries.collapsed(toFeatures: limit)
  }

  /// Gives each `.separator` a stable identity derived from the entry before it so multiple
  /// separators never collide on `"separator"` in SwiftUI's `ForEach`.
  private var identifiedVisible: [IdentifiedRow] {
    var previousID = "start"
    var rows: [IdentifiedRow] = []
    rows.reserveCapacity(visible.count)
    for entry in visible {
      let id: String
      if case .separator = entry {
        id = "separator-after:\(previousID)"
      } else {
        id = entry.id
        previousID = id
      }
      rows.append(IdentifiedRow(id: id, entry: entry))
    }
    return rows
  }

  private var hiddenCount: Int { entries.featureCount - visible.featureCount }

  @ViewBuilder private var fadeMask: some View {
    if isExpanded || hiddenCount == 0 {
      Rectangle()
    } else {
      // Fades the last rows rather than cutting them off square: a hard edge at a group
      // boundary reads as the end of the list rather than a fold in it. Stops short of
      // fully transparent so the final row stays legible enough to be worth reading.
      LinearGradient(
        stops: [
          .init(color: .black, location: 0),
          .init(color: .black, location: 0.72),
          .init(color: .black.opacity(0.12), location: 1),
        ], startPoint: .top, endPoint: .bottom)
    }
  }
}

// MARK: - Rows

private struct HeadingRow: View {
  let text: String
  let isProminent: Bool

  var body: some View {
    HStack(spacing: 8) {
      if isProminent {
        Image(systemName: "arrow.up.circle.fill").foregroundStyle(.tint)
      }
      Text(text)
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(isProminent ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
    }
    .padding(.top, 4)
  }
}

private struct FeatureRow: View {
  let capability: PrivateAPICapability
  let availability: FeatureAvailability

  var body: some View {
    HStack(alignment: .top, spacing: 10) {
      // A distinct glyph per state, not color alone: the difference between these rows has
      // to survive being read by somebody who cannot tell green from gray.
      Image(systemName: symbol)
        .foregroundStyle(isDimmed ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.tint))
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(capability.title)
          .font(.body)
          .foregroundStyle(isDimmed ? .secondary : .primary)
        Text(capability.summary)
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 0)
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel("\(capability.title). \(capability.summary) \(accessibilitySuffix)")
  }

  private var symbol: String {
    switch availability {
    case .available: "checkmark.circle.fill"
    case .needsPrivateAPI: "lock.circle"
    case .needsNewerMacOS: "arrow.up.circle"
    // Not the upgrade arrow: nothing says an upgrade brings it back.
    case .missingFromMessages: "xmark.circle"
    // Distinct from the padlock on purpose: the Private API one means "set something up",
    // and this one means "this is part of a paid tier". The same symbol for both would read
    // as one obstacle with two explanations.
    case .needsSubscription: "star.circle"
    }
  }

  private var isDimmed: Bool { availability != .available }

  private var accessibilitySuffix: String {
    switch availability {
    // Not "on this Mac": the subscription card lists whichever release the reader picked,
    // and a row there is available on that one.
    case .available: "Available."
    case .needsPrivateAPI: "Needs the Private API to be set up."
    case .needsNewerMacOS:
      "Needs \(PrivateAPICapability.releaseName(capability.minimumMacOS))."
    case .missingFromMessages: "Not in this Mac's version of Messages."
    case .needsSubscription(let tier):
      "Included with the \(tier.displayName) subscription."
    }
  }
}
