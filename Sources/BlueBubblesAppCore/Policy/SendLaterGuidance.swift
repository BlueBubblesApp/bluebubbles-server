//  SendLaterGuidance
//  What the Scheduled Messages page says about Apple's own Send Later.
//
//  The page is the server's timer: it holds a message in `app.db` and sends it when the clock
//  comes round, which means this Mac has to be awake and the server running at the time.
//  Messages has had its own scheduling since macOS 15, Send Later, where iMessage holds the
//  message and delivers it whether or not this Mac is up. For anyone who can use that it is
//  the better tool, and the page should say so rather than let them find out from a message
//  that waited on a sleeping Mac. It needs the Private API, and it sends once: a recurring
//  message is the one thing only this page does, and every answer below says that.
//
//  Whether this Mac's Messages has Send Later is decided by `CapabilityConditions.assess`,
//  the decision `GET /api/v2/server/capabilities` and the features cards make, from the same
//  conditions (`AppModel.featureConditions(on:)`). So the Messages helper's report wins over
//  the version table, as it does for the route: on a release whose table has Send Later but
//  whose Messages the helper found without it, the route says `not_resolved_by_helper`, the
//  card says it is missing, and this notice does not recommend it. Deciding from the table
//  alone, it did. The minimum version in the sentences is read from the capability catalog,
//  which is the one place that number lives.
//
//  The Private API half is NOT the assessment's. The assessment asks whether the helper is
//  connected this minute; this notice asks whether the switch is on, because it is about
//  which tool to reach for, and the status card on the Private API tab is where a helper that
//  is not answering gets diagnosed. Not a View, so the sentences can be asserted from a
//  test; see `SendLaterGuidanceTests`.

import BBPrivateAPICatalog

package enum SendLaterGuidance: Equatable {
  /// This Mac predates Send Later. Scheduling here is the only option, and it is fine.
  case unavailable(macOSMajor: Int)
  /// The release should have Send Later, but the Messages helper looked for it in this Mac's
  /// Messages and did not find it. Scheduling here is the only option.
  case notInThisMessages
  /// Send Later would work on this Mac, but the Private API is off.
  case needsPrivateAPI
  /// Send Later works on this Mac and should be the first choice.
  case recommended

  /// The guidance for the Mac `conditions` describe, with the Private API switch in
  /// `privateAPI`.
  package init(conditions: CapabilityConditions, privateAPI: PrivateAPIPresence) {
    // Only the macOS half of the reasons is read. The notice names the subscription in every
    // case that recommends Send Later, so whether this server holds one changes no answer,
    // and the helper half is the switch below.
    let reasons = conditions.assess(Self.capability, tier: nil).reasons
    if reasons.contains(.notResolvedByHelper) {
      self = .notInThisMessages
      return
    }
    if reasons.contains(.needsNewerMacOS) {
      self = .unavailable(macOSMajor: conditions.macOSMajor)
      return
    }
    // `enabledButNotWorking` counts as on; see the header.
    self = privateAPI == .notEnabled ? .needsPrivateAPI : .recommended
  }

  private static let capability = PrivateAPICapability.sendLater

  /// The first macOS with Send Later, from the catalog rather than restated here.
  package static var minimumMacOS: Int { capability.minimumMacOS }

  private static var minimumRelease: String {
    PrivateAPICapability.releaseName(minimumMacOS)
  }

  package var title: String {
    switch self {
    case .unavailable, .notInThisMessages: "Scheduling here is the right tool on this Mac"
    case .needsPrivateAPI, .recommended: "Send Later in Messages is the better way to schedule"
    }
  }

  /// One entry per paragraph, in the order they are read.
  package var messages: [String] {
    switch self {
    case .unavailable(let macOSMajor):
      [
        "Messages has its own Send Later from \(Self.minimumRelease), and this Mac is on "
          + "\(PrivateAPICapability.releaseName(macOSMajor)). Until it is upgraded, "
          + "scheduling here is the way: the server holds the message and sends it at the "
          + "time, so this Mac has to be awake and the server running."
      ]
    // Not "upgrade": the release is new enough, and it is this Mac's Messages that lacks it.
    // The subscription is not mentioned, for the reason `.unavailable` gives: buying it would
    // not bring Send Later to this Messages.
    case .notInThisMessages:
      [
        "Messages normally has its own Send Later from \(Self.minimumRelease), but the "
          + "Private API checked this Mac's Messages and did not find it. Scheduling here is "
          + "the way: the server holds the message and sends it at the time, so this Mac has "
          + "to be awake and the server running."
      ]
    case .needsPrivateAPI:
      [
        Self.howItDiffers,
        "Send Later needs the Private API, which is not turned on. Scheduling here works "
          + "without it.",
        Self.onlyHereRepeats,
        Self.whichOneIsPaid,
      ]
    case .recommended:
      [
        Self.howItDiffers,
        "The Private API is on, so a client can schedule with Send Later, and the message "
          + "shows in Messages until it goes out.",
        Self.onlyHereRepeats,
        Self.whichOneIsPaid,
      ]
    }
  }

  /// Whether the notice should offer a way to the Private API tab.
  package var offersPrivateAPISetup: Bool { self == .needsPrivateAPI }

  private static var howItDiffers: String {
    "On \(minimumRelease) and later, Messages can hold a message and deliver it at a chosen "
      + "time itself, whether or not this Mac is awake or the server is running. A message "
      + "scheduled here is sent by the server's own timer, so both have to be up."
  }

  /// Said on the free feature's own page, because this notice recommends the paid one.
  ///
  /// Send Later's routes are `minimumTier: .pro`, so a server without a subscription answers
  /// them with a 402. Recommending it without saying so sends somebody off to a client, has
  /// the client refuse, and leaves them to work out which of the two things called scheduling
  /// they are not allowed to use — which is the same confusion the capability's own title was
  /// changed to avoid. It is not said on `.unavailable`: there is nothing to buy that would
  /// bring Send Later to a Mac below the floor.
  private static let whichOneIsPaid =
    "Send Later is part of the BlueBubbles subscription. Scheduling on this page is part of "
    + "the server and always free."

  private static let onlyHereRepeats =
    "One thing that only this feature does is scheduling recurring messages. Send Later sends "
    + "once, so a message that goes out hourly, daily, weekly, monthly or yearly is scheduled here."
}
