//  ServerComposition+Routes
//  Which route groups are mounted, and the handler for every route.
//
//  A group whose `MountCondition` is false is absent from the router and its paths 404,
//  which is how an unconfigured subsystem stays unregistered. Every mounted route has a real
//  controller: `RunningServer.start` refuses to start while one is missing, so a route added
//  to the table without its controller fails at launch instead of answering.

import BBDiagnostics
import BBEvents
import BBHTTPAPI
import BBHandlers
import BBSettings

extension ServerComposition {

  // MARK: - Routes

  /// The additive route groups this server mounts, read from its settings.
  ///
  /// Every setting read here, directly or through `isMounted`, must be
  /// `application: .composition`, because only a restart re-reads it.
  /// `MountDecisionTests` flips every other setting and fails if the result moves.
  static func routeGroups(settings: SettingsStore) async -> [RouteGroup] {
    await routeGroups(
      authMode: await settings.get(Settings.authMode),
      codecs: await codecNegotiator(settings: settings),
      features: Set(await settings.featureStates().filter(\.value).keys.map(\.id))
    )
  }

  /// The additive route groups for one configuration, in mount order.
  static func routeGroups(
    authMode: AuthMode,
    codecs: CodecNegotiator,
    features: Set<String> = []
  ) async -> [RouteGroup] {
    AdditiveRoutes.all
      .filter {
        isMounted($0.condition, authMode: authMode, codecs: codecs, features: features)
      }
      .map(\.group)
  }

  /// What each `MountCondition` reads.
  static func isMounted(
    _ condition: MountCondition,
    authMode: AuthMode,
    codecs: CodecNegotiator,
    features: Set<String>
  ) -> Bool {
    switch condition {
    // v2 is not opt-in. v1 is frozen and stays frozen, which is what protects an existing
    // client; v2 is a separate prefix no v1 client asks for, and a capability nobody can
    // reach without first being told to flip a hidden setting may as well not exist.
    case .always: true
    // Feature flags, each off by default: a capability not ready to be reachable at all.
    case .findMy: features.contains(Features.findMy.id)
    case .findMyLocationSharing:
      features.contains(Features.findMy.id)
        && features.contains(Features.findMyLocationSharing.id)
    // Under `auth_mode = password` these paths 404, not 401: the route table matches the
    // reference's, and a 401 would say the endpoint exists.
    case .tokenAuth: authMode != .password
    // On a legacy-only server nobody can call hydration, so it does not exist.
    case .nonLegacyCodec: codecs.serverPreference != .legacyV1
    }
  }

  static func buildHandlers(
    context: AppContext,
    authMode: AuthMode,
    codecs: CodecNegotiator,
    logSink: FileSink? = nil
  ) async -> HandlerRegistry {
    var registry = HandlerRegistry()

    CoreHandlers.register(into: &registry, context: context)
    LandingHandlers.register(into: &registry, context: context)
    FindMyHandlers.register(into: &registry, context: context)
    FaceTimeHandlers.register(into: &registry, context: context)
    ReadHandlers.register(into: &registry, context: context)
    WriteHandlers.register(into: &registry, context: context)
    AdminHandlers.register(into: &registry, context: context)
    AdminHandlers.registerSubscription(into: &registry, context: context)
    AdminHandlers.registerCapabilities(into: &registry, context: context)
    ContactHandlers.register(into: &registry, context: context)
    ContactSyncHandlers.register(into: &registry, context: context)
    ScheduleHandlers.register(into: &registry, context: context)
    SystemHandlers.register(into: &registry, context: context, logSink: logSink)
    MediaHandlers.register(into: &registry, context: context)
    StickerHandlers.register(into: &registry, context: context)
    GenmojiHandlers.register(into: &registry, context: context)
    PushHandlers.register(into: &registry, context: context)
    UploadHandlers.register(into: &registry, context: context)
    UpdateHandlers.register(into: &registry, context: context)
    SecurityHandlers.register(into: &registry, context: context)
    MCPHandlers.register(into: &registry, context: context)
    // Registered exactly when their groups mount, so neither is constructed on a server
    // that cannot reach it.
    if isMounted(.tokenAuth, authMode: authMode, codecs: codecs, features: []) {
      AuthHandlers.register(into: &registry, context: context)
    }
    if isMounted(.nonLegacyCodec, authMode: authMode, codecs: codecs, features: []) {
      HydrationHandlers.register(into: &registry, context: context)
    }
    return registry
  }
}
