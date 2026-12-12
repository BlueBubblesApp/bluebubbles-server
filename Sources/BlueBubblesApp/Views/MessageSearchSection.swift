//  MessageSearchSection
//  The message search index: the switch, what it is doing, and the one action that is not a
//  setting.
//
//  **The switch is drawn HERE, not by the generated page.** It is `isInternal`, listed by
//  `MessageSearchPanel`, and rendered with the same `SettingRow` every other setting uses,
//  so there is one description of it rather than two. Left to the generated page it would
//  be a row in Features between Startup Delay and Hide Dock Icon, with the state it turns on
//  in a separate section further down the tab.
//
//  What a declaration cannot express is STATE: a backfill that is still running, a count
//  worth seeing, or a Mac whose SQLite cannot hold an index at all. Those need a reader,
//  which is `MessageSearchStatusModel`, deciding through `MessageSearchStatus`; this file
//  draws what it read. The status card appears only once the feature is on, the rule
//  `GroupChatShortcutSection` follows: with it off, the switch above it already says so.
//
//  IT READS THE STORE, NOT THE SERVICE. What a person wants to know here is the state of the
//  index — does it exist, is it finished, how much is in it — and that lives in the file. The
//  app has no business looking up a concrete service either: the registry owns services, not
//  the other way round. Rebuilding is the same shape, a flag the indexer acts on rather than
//  a restart this screen orders.
//
//  THE EXCEPTION IS THE SERVICE NOT RUNNING, which the followed health says and the file cannot.
//  There is no open store to read then, and reading one would say "The index could not be read"
//  beside a switch that is on, when the truth is a missing permission. It says that instead, and
//  leads to the service's page, which is where the permission and Try Again are.

import BBBuiltIns
import BBCore
import BBIMessage
import BBServiceKit
import BBSettings
import BlueBubblesAppCore
import BlueBubblesServerCore
import SwiftUI

struct MessageSearchSection: View {

  let model: AppModel
  /// Drawn on the service's own page rather than the General tab. The title block there already
  /// says the service is not running, and there is nowhere further to lead.
  let isOnServicePage: Bool

  /// The reads and Rebuild, off the view; see `MessageSearchStatusModel`.
  @BuiltOnce private var page: MessageSearchStatusModel

  init(model: AppModel, isOnServicePage: Bool = false) {
    self.model = model
    self.isOnServicePage = isOnServicePage
    _page = BuiltOnce(wrappedValue: model.pages.messageSearchStatus())
  }

  private var isEnabled: Bool? { page.isEnabled }
  private var status: MessageSearchStatus? { page.status }

  var body: some View {
    section
      .task(id: RefreshKey(model)) { await page.refresh() }
  }

  /// What makes this section read the store again.
  ///
  /// The server phase, so starting the server re-reads rather than leaving whatever was on
  /// screen when it was stopped — the rule `ScreenReloadPolicyTests` enforces.
  ///
  /// **And the indexer's own health, which is the half that was missing.** The interesting
  /// change here happens entirely inside the service, seconds to minutes after this view
  /// appeared: a backfill walking the table while the count climbs. Keyed on the phase
  /// alone, "Building the index… 0 messages so far" sat at zero for the whole run unless
  /// the user navigated away and back, and the report the service sends on every page —
  /// `setState` calling `serviceHealthDidChange()`, built for exactly this — reached
  /// nobody here. The sidebar's background list also follows it, since the health carries the
  /// walk's fraction; see `BackgroundActivity.forService`.
  ///
  /// The health is the TRIGGER, not the content: what gets rendered is read back from the
  /// file. The reason the health carries a count at all is so this key changes.
  private struct RefreshKey: Equatable {
    let isRunning: Bool
    let indexerHealth: ServiceHealth?

    @MainActor init(_ model: AppModel) {
      isRunning = model.phase.isRunning
      indexerHealth = model.serviceState.health(BuiltInManifests.ID.messageSearch)
    }
  }

  private var section: some View {
    // The section is the card: a `GlassCard` inside it would be glass sampling glass.
    SettingsSection("Message Search", subtitle: Self.subtitle) {
      VStack(alignment: .leading, spacing: SettingsMetrics.cardStackSpacing) {
        ForEach(MessageSearchPanel.settings, id: \.id) { setting in
          SettingRow(setting: setting, model: model)
        }
        if isEnabled == true, !(isOnServicePage && status == .notRunning) {
          Divider()
          statusLine
          if case .ready = status {
            Divider()
            rebuildRow
          }
        }
      }
      .padding(.vertical, 2)
    } trailing: {
      if isEnabled == true, status == nil {
        Text("Reading…").font(.caption).foregroundStyle(.secondary)
      }
    }
  }

  private static let subtitle =
    "Recent versions of macOS stopped storing the words of a message where other apps can "
    + "read them, so searching message text finds almost nothing. An index on this Mac "
    + "answers those searches: it holds which words appear in which message, never the "
    + "messages themselves."

  @ViewBuilder private var statusLine: some View {
    switch status {
    case nil:
      // Said out loud rather than shown as an empty row. A section that reads from the
      // server has to admit when it is reading; see `ScreenLoadingStatePolicyTests`.
      Label("Reading the index…", systemImage: "clock")
        .font(.callout).foregroundStyle(.secondary)

    case .unsupported(let reason):
      VStack(alignment: .leading, spacing: 4) {
        Label("Not available on this Mac", systemImage: "exclamationmark.triangle")
          .font(.callout).foregroundStyle(.secondary)
        Text(reason).font(.caption).foregroundStyle(.secondary)
      }
      .accessibilityElement(children: .combine)

    case .building(let indexed):
      VStack(alignment: .leading, spacing: 4) {
        Label("Building the index…", systemImage: "arrow.triangle.2.circlepath")
          .font(.callout)
        // A count rather than a bar. The sidebar has the bar, drawn from the service's
        // health, where the walk's extent is known; this section reads the store, which
        // holds the count and no extent, and a bar against a total re-read from a live
        // database reaches 100% and keeps going, which is worse than no bar.
        Text(
          "\(indexed.formatted()) messages so far. Searching works, but will not find "
            + "everything until this finishes."
        )
        .font(.caption).foregroundStyle(.secondary)
      }
      .accessibilityElement(children: .combine)

    case .ready(let indexed):
      Label(
        "\(indexed.formatted()) messages indexed", systemImage: "checkmark.circle.fill"
      )
      .font(.callout).foregroundStyle(.secondary)

    case .unreadable(let reason):
      VStack(alignment: .leading, spacing: 4) {
        Label("The index could not be read", systemImage: "exclamationmark.triangle")
          .font(.callout).foregroundStyle(.secondary)
        Text(reason).font(.caption).foregroundStyle(.secondary)
      }
      .accessibilityElement(children: .combine)

    case .notRunning:
      HStack(alignment: .firstTextBaseline) {
        if let manifest = IntegrationCatalog.manifest(BuiltInManifests.ID.messageSearch),
          let line = model.statusLine(for: manifest)
        {
          ServiceStatusLine(line)
        }
        Spacer(minLength: 16)
        if !isOnServicePage {
          Button("Open Message Search") {
            model.navigate(to: .service(BuiltInManifests.ID.messageSearch))
          }
        }
      }
    }
  }

  @ViewBuilder private var rebuildRow: some View {
    HStack(alignment: .firstTextBaseline) {
      VStack(alignment: .leading, spacing: 2) {
        Text("Rebuild").font(.callout)
        Text(
          "Reads your history again from the beginning. Worth doing if search starts "
            + "missing things; it takes about a minute and search keeps working meanwhile."
        )
        .font(.caption).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 16)
      Button("Rebuild") { Task { await page.rebuild() } }
        .disabled(page.runner.isRunning)
    }
    if let failure = page.runner.failure {
      ErrorLine(failure)
    }
  }
}
