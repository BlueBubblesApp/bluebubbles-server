//  CommunityLinks
//  Documentation, Discord and Donate, behind one toolbar button beside the notification bell.
//
//  Three, and a deliberate three: how do I do this, where do I ask, and how do I support it.
//  The site and source links go where the docs link already leads.
//
//  ONE button, not a row of three. The toolbar belongs to the page in front, and links that
//  are the same on every page take its room on every page. A menu also shows each link's
//  name, which three bare glyphs do not.
//
//  URLs are copied from the website's own link list rather than typed from memory.
//  `discord.gg/6nrGRHT` in particular is an invite code that cannot be guessed or checked by
//  eye, and a wrong one is a dead end that looks like a working button. It is the invite the
//  website and the client use; the Electron app's sidebar carried an older one.
//
//  See `docs/agents/architecture.md`.

import SwiftUI

struct CommunityLink: Identifiable, Sendable {
  let id: String
  let title: String
  let symbol: String
  let url: URL

  /// The three, in the order they appear.
  ///
  /// Docs first because it is the one with an answer in it; donate last because a support
  /// link that leads the row reads as a nag.
  static let all: [CommunityLink] = [
    .init(
      id: "docs", title: "Documentation", symbol: "book",
      url: URL(string: "https://docs.bluebubbles.app")!
    ),
    .init(
      id: "discord", title: "Join our Discord", symbol: "bubble.left.and.bubble.right",
      url: URL(string: "https://discord.gg/6nrGRHT")!
    ),
    .init(
      id: "donate", title: "Support BlueBubbles", symbol: "heart",
      url: URL(string: "https://bluebubbles.app/donate")!
    ),
  ]
}

/// The toolbar menu.
///
/// `Button` + `openURL` rather than `Link` inside it: a `Link` in a menu renders in the
/// accent color beside items that are not, and a `Button` is what every other menu item in
/// the app is. The label carries its text, so the control has a name without an
/// `accessibilityLabel`; a toolbar draws the symbol alone.
struct CommunityLinks: View {

  @Environment(\.openURL) private var openURL

  var body: some View {
    Menu {
      ForEach(CommunityLink.all) { link in
        Button {
          openURL(link.url)
        } label: {
          Label(link.title, systemImage: link.symbol)
        }
      }
    } label: {
      Label("Help and Community", systemImage: "questionmark.circle")
    }
    .menuIndicator(.hidden)
    .help("Documentation, Discord and supporting BlueBubbles")
  }
}
