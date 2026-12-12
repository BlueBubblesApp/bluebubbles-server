//  WebhookEditor
//  Registering an endpoint, and choosing what gets sent to it.
//
//  A URL field alone would subscribe every endpoint to `["*"]`, which is a real loss of
//  function: an endpoint that wants `new-message` is also handed every typing indicator,
//  every FindMy location update and every backup event.
//
//  The same sheet edits an existing webhook, through `webhook.update`: `createWebhook`
//  upserts on the URL, so "save" on a changed address through that path would leave the old
//  address registered and still being POSTed to.
//
//  That upsert is also why this sheet knows about the OTHER webhooks. Adding a URL that is
//  already registered is not an error at the database; it silently rewrites that row's
//  subscription, so someone re-adding an endpoint they already had would quietly replace its
//  events and see a list that had not grown. The Electron UI refused it outright; this offers
//  the thing the person probably meant instead.
//
//  A signing secret is GENERATED here and shown once, in this sheet, before it is saved. It
//  is never read back: the row says only whether one is set, so an existing secret can be
//  replaced or removed and not displayed. A person who has lost it generates a new one and
//  gives that to the receiver, which is the same thing they would do after a leak.
//
//  See `.claude/docs/architecture.md`.

import BBAppStore
import BBCore
import BBEvents
import BBInterfaces
import BlueBubblesAppCore
import BlueBubblesServerCore
import SwiftUI

struct WebhookEditor: View {

  /// The registered list's door; its every write runs as the operator.
  let webhooks: WebhooksModel
  /// The webhook to open on, or nil to register a new one.
  var initial: Webhook?
  /// Every registered webhook, for the duplicate check. Passed in rather than re-fetched:
  /// the list is already loaded on the page that presents this sheet.
  var existing: [Webhook] = []
  let onDone: () -> Void

  @Environment(\.dismiss) private var dismiss

  @State private var url = ""
  @State private var subscription = EventSubscription()
  /// The save in flight and why it was refused, run as the operator.
  @BuiltOnce private var runner = ActionRunner()
  /// The webhook being edited. Seeded from `initial`, and changed by "Edit That One" when
  /// the URL turns out to be one already registered.
  @State private var target: Webhook?
  @State private var hasLoaded = false
  /// Off for a new endpoint, and whatever the row says for an existing one. See
  /// `WebhookTarget.followRedirects`.
  @State private var followRedirects = Webhook.defaultFollowRedirects
  /// Whether deliveries are signed once this is saved.
  @State private var signRequests = false
  /// A secret generated in this sheet and not yet saved. Shown, so it can be copied to the
  /// receiver; nil when the sheet has generated none, which on a signed webhook means "keep
  /// the one it has".
  @State private var newSecret: String?

  private var isEditing: Bool { target != nil }

  var body: some View {
    SheetScaffold(
      title: isEditing ? "Edit Webhook" : "Add a Webhook",
      subtitle: "The server POSTs a JSON body of `{\"type\": …, \"data\": …}` to this URL "
        + "when a subscribed event happens.",
      confirmTitle: isEditing ? "Save" : "Add",
      isConfirmEnabled: canSave && !runner.isRunning,
      error: runner.failure,
      confirm: { await save() }
    ) {
      endpointSection
      signingSection
      eventsSection
    }
    .onAppear(perform: loadInitial)
  }

  // MARK: - Sections

  private var endpointSection: some View {
    SettingsSection("Endpoint") {
      SettingsWideRow(
        title: "URL",
        help: "An http or https URL this server can reach."
      ) {
        TextField("https://example.com/hook", text: $url)
          .textFieldStyle(.roundedBorder)
          .controlSize(.large)
      }

      SettingsDivider()

      SettingsRow(
        title: "Follow Redirects",
        help: "Off means a 3xx from this endpoint is reported as a failed delivery instead "
          + "of being followed. Leave it off unless your endpoint is behind something that "
          + "redirects: a redirect can send your message content somewhere you did not "
          + "register.",
        footnotes: followRedirects
          ? [
            SettingsFootnote(
              text: "Whatever this endpoint redirects to will receive your messages, "
                + "including addresses on this Mac's own network.",
              symbol: "exclamationmark.triangle",
              tone: .attention
            )
          ] : [],
        controlWidth: nil
      ) {
        Toggle("", isOn: $followRedirects)
          .labelsHidden()
          .toggleStyle(.switch)
      }

      // The duplicate is caught HERE rather than at save time, because the useful
      // response is not "no"; it is the row they already have, with a way into it.
      if let conflict {
        SettingsDivider()
        VStack(alignment: .leading, spacing: 8) {
          SettingsFootnote(
            text: "This URL is already registered, receiving "
              + "\(EventSubscription(wireValues: conflict.subscribedEvents).summary.lowercased())"
              + ". Adding it again would replace those subscriptions.",
            symbol: "exclamationmark.triangle",
            tone: .attention
          )
          Button("Edit That One Instead") { adopt(conflict) }
            .buttonStyle(.link)
        }
        .padding(.vertical, 4)
      }
    }
  }

  private var signingSection: some View {
    SettingsSection(
      "Signing",
      subtitle: "Lets the endpoint check that a request came from this server. Each POST "
        + "carries `x-bluebubbles-timestamp` and `x-bluebubbles-signature: sha256=…`, an "
        + "HMAC-SHA256 of `<timestamp>.<body>` under the secret."
    ) {
      SettingsRow(
        title: "Sign Requests",
        help: "Off sends requests unsigned, as every webhook was before this switch existed.",
        controlWidth: nil
      ) {
        Toggle("", isOn: $signRequests)
          .labelsHidden()
          .toggleStyle(.switch)
          .onChange(of: signRequests) { _, isOn in
            // A secret appears the moment one is needed, so the person can copy it before
            // saving. Turning the switch back off discards it: nothing was saved.
            if isOn, newSecret == nil, target?.hasSigningSecret != true {
              newSecret = WebhookSignature.generateSecret()
            } else if !isOn {
              newSecret = nil
            }
          }
      }

      if signRequests {
        SettingsDivider()
        SettingsWideRow(
          title: "Secret",
          help: newSecret == nil
            ? "A secret is set. It is not shown again after it is saved; generate a new one "
              + "if the endpoint no longer has it."
            : "Give this to the endpoint now. It is not shown again after you save."
        ) {
          HStack {
            CopyableValue(newSecret ?? "", placeholder: "Set, and not shown")
            Spacer()
            Button(newSecret == nil ? "Generate New Secret" : "Regenerate") {
              newSecret = WebhookSignature.generateSecret()
            }
          }
        }
        if newSecret != nil, target?.hasSigningSecret == true {
          SettingsFootnote(
            text: "Saving replaces the current secret. The endpoint rejects every delivery "
              + "until it has the new one.",
            symbol: "exclamationmark.triangle",
            tone: .attention
          )
        }
      }
    }
  }

  /// What saving does to the secret. Nil leaves it, which is what a signed webhook saved
  /// with no new secret wants, and an unsigned one saved with signing still off.
  private var signingChange: WebhookSigningSecretChange? {
    if signRequests {
      return newSecret.map(WebhookSigningSecretChange.set)
    }
    return target?.hasSigningSecret == true ? .remove : nil
  }

  private var eventsSection: some View {
    SettingsSection(
      "Event Subscriptions",
      subtitle: "Which events this endpoint receives. Everything else is not sent to it "
        + "at all."
    ) {
      EventSubscriptionPicker(
        subscription: $subscription,
        emptyWarning: "Pick at least one event, or switch back to All events. An "
          + "endpoint subscribed to nothing is never called."
      )
    } trailing: {
      Text(subscription.isAllEvents ? "All" : "\(subscription.selected.count) selected")
        .font(.callout).foregroundStyle(.tertiary)
    }
  }

  // MARK: - Duplicates

  /// A different webhook already registered for the URL being typed.
  private var conflict: Webhook? {
    let address = url.trimmingCharacters(in: .whitespaces).lowercased()
    guard !address.isEmpty else { return nil }
    let editingID = target?.id
    return existing.first { $0.url.lowercased() == address && $0.id != editingID }
  }

  /// Switches the sheet onto the webhook that already holds this URL.
  private func adopt(_ hook: Webhook) {
    target = hook
    url = hook.url
    subscription = EventSubscription(wireValues: hook.subscribedEvents)
    followRedirects = hook.followRedirects
    signRequests = hook.hasSigningSecret
    newSecret = nil
    runner.report(nil)
  }

  // MARK: - Loading and saving

  private var canSave: Bool {
    guard !url.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
    // A duplicate blocks the save rather than warning and proceeding. The upsert behind
    // it is silent and lossy, so there is nothing useful on the other side of "save
    // anyway" that "Edit That One Instead" does not do better.
    // Signing switched on needs a secret: a new one, or the one the webhook already has.
    let hasSecret = !signRequests || newSecret != nil || target?.hasSigningSecret == true
    return subscription.isValid && conflict == nil && hasSecret
  }

  private func loadInitial() {
    // `onAppear` can run more than once for one presentation; re-seeding would throw away
    // whatever had been typed.
    guard !hasLoaded else { return }
    hasLoaded = true
    guard let initial else { return }
    target = initial
    url = initial.url
    subscription = EventSubscription(wireValues: initial.subscribedEvents)
    followRedirects = initial.followRedirects
    signRequests = initial.hasSigningSecret
  }

  private func save() async {
    let address = url.trimmingCharacters(in: .whitespaces)
    let events = subscription.wireValues
    // Through `webhooks`, whose every write runs as the operator; a refusal (or no
    // server) is said in the sheet's error line.
    await runner.perform {
      if let id = target?.id {
        try await webhooks.update(
          id: id, url: address, events: events, followRedirects: followRedirects,
          signingSecret: signingChange)
      } else {
        try await webhooks.register(
          url: address, events: events, followRedirects: followRedirects,
          signingSecret: signingChange)
      }
      onDone()
      dismiss()
      return nil
    }
  }
}
