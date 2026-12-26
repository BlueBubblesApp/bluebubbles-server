//  HomeCard
//  One of Home's summary cards: a heading, a way to the page that owns the detail, and the
//  summary under them.
//
//  A `ContentCard`, like the header above it and every card on the settings pages, so Home
//  reads as the same app as the rest of the window. A figure's value is set against the
//  trailing edge (`HomeFigure`), so a card's numbers line up in one column however long
//  their labels are.

import BlueBubblesAppCore
import SwiftUI

struct HomeCard<Content: View>: View {
  let title: String
  let symbol: String
  /// The page that owns this summary, and the words on the button that goes there. Nil for a
  /// card that is the only place its content lives.
  var destination: (label: String, action: () -> Void)?
  private let content: Content

  init(
    _ title: String,
    symbol: String,
    destination: (label: String, action: () -> Void)? = nil,
    @ViewBuilder content: () -> Content
  ) {
    self.title = title
    self.symbol = symbol
    self.destination = destination
    self.content = content()
  }

  var body: some View {
    ContentCard {
      VStack(alignment: .leading, spacing: SettingsMetrics.cardStackSpacing) {
        HStack(spacing: 8) {
          // Readable inside a `Skeleton`, so the gray card still says which card it is.
          Label(title, systemImage: symbol).font(.headline).unredacted()
          Spacer(minLength: 8)
          if let destination {
            Button(destination.label, action: destination.action)
              .controlSize(.small)
          }
        }
        content
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
  }
}

/// A label and a number on one line, the unit every Home card is built from.
///
/// The label at the leading edge and the value at the trailing one, so the values down a
/// card end on one line: set side by side, each value starts wherever its own label
/// happens to end, and a column of figures reads as ragged. Under `fixedSize()` the two
/// close up again, for a figure set inline in a row of them.
struct HomeFigure: View {
  let label: String
  let value: String
  var tone: StatusTone?

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 12) {
      Text(label).foregroundStyle(.secondary)
      Spacer(minLength: 0)
      Text(value)
        .monospacedDigit()
        .foregroundStyle(tone.map(\.tint) ?? .primary)
        .multilineTextAlignment(.trailing)
        .rollsFigure(value)
    }
    .font(.callout)
    // One stop, as a name and its value.
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(label)
    .accessibilityValue(value)
  }
}
