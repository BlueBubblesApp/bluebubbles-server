//  PageIntro
//  One sentence on what a page is, on the window itself, with the rest behind a button.
//
//  A page that opens with a card of paragraphs makes everyone read past them on every
//  visit to reach the content, and the person they were written for reads them once. So
//  the page says what it is in a line, and what somebody works out only by being surprised
//  (what this list does not change, why a thing is configured elsewhere) is one press away
//  for whoever is surprised.
//
//  No card and no color: it describes how the page works, and nothing on it is wrong.

import SwiftUI

struct PageIntro: View {

  let summary: String
  /// The heading over the paragraphs in the popover.
  let detailTitle: String
  /// One entry per paragraph. Each is distinct, which is what identifies it.
  let details: [String]

  @State private var isShowingDetails = false

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 6) {
      // No `fixedSize`: over a table that fills the page, a line that refuses to be
      // squeezed makes the page's minimum height the line's height at no width at all,
      // and the page then outgrows its window.
      Text(summary)
        .font(.callout)
        .foregroundStyle(.secondary)
      Button {
        isShowingDetails = true
      } label: {
        Image(systemName: "info.circle")
      }
      .buttonStyle(.borderless)
      .help(detailTitle)
      .accessibilityLabel("More about this page")
      .popover(isPresented: $isShowingDetails, arrowEdge: .bottom) {
        VStack(alignment: .leading, spacing: 10) {
          Text(detailTitle).font(.headline)
          ForEach(details, id: \.self) { paragraph in
            Text(paragraph)
              .font(.callout)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        .padding(18)
        .frame(width: Self.popoverWidth, alignment: .leading)
      }
    }
  }

  /// Wide enough that a paragraph is a few lines, narrow enough to stay a popover.
  private static let popoverWidth: CGFloat = 400
}
