//  RouteMounting
//  Which additive groups the router mounts, and what decides it, declared once.
//
//  Whether a route is reachable is decided in exactly two places, and they are different
//  questions. MOUNTING (this file) decides whether a path exists at all, and is settled once,
//  when the composition is assembled. A `RouteGate` decides whether a mounted route will
//  serve this request, and is checked on every request. A switch that applies live therefore
//  belongs to a gate and never to a mount condition. A group mounted on a live switch and
//  gated on it as well disagrees with itself until a restart nobody is asked for: switched
//  on, it answers 404; switched off, 403 rather than 404.
//
//  `ServerComposition.routeGroups` evaluates these conditions, and `RouteCatalog` documents
//  them, both from `AdditiveRoutes.all`: the router and the generated reference are built off
//  one list. `MountDecisionTests` fails the build if a setting that is not
//  `application: .composition` can change what is mounted.

/// What has to be true, at assembly, for a group to be in the router.
///
/// **A NAME, like `RouteGate`.** This module does not know `BBSettings`; the composition root
/// says what each case reads, through an exhaustive switch, so a new case does not compile
/// until something evaluates it. Every setting a case reads must be one that only a restart
/// applies.
package enum MountCondition: String, Sendable, CaseIterable {
  /// Mounted on every server. A switch the group sits behind is a `RouteGate`.
  case always
  /// The `findMy` feature flag.
  case findMy
  /// The `findMy` AND `findMyLocationSharing` feature flags. Nested because the sharing
  /// routes share the FindMy prefix and are meaningless without its status route.
  case findMyLocationSharing
  /// `auth_mode` is anything but `password`, under which these paths must 404.
  case tokenAuth
  /// A payload codec other than legacy-v1 is enabled.
  case nonLegacyCodec
}

/// An additive group and what mounts it.
package struct MountedGroup: Sendable {
  package let group: RouteGroup
  package let condition: MountCondition

  init(_ group: RouteGroup, _ condition: MountCondition = .always) {
    self.group = group
    self.condition = condition
  }
}

extension AdditiveRoutes {

  /// Every additive group, in the order the router mounts them.
  ///
  /// Order is load-bearing: the router takes the first match, and several groups share a
  /// prefix (`message`, `facetime`, `icloud/findmy`). Anything that matches a path back to
  /// its template (the fixture coverage, the replay tiers) reads this order too.
  ///
  /// `security`, `findMySharing` and the FaceTime diagnostics are `#if DEBUG` inside their
  /// own definitions and are empty in a release build. That is a compile-time gate, not a
  /// mount condition: a runtime switch over them could be flipped by whoever holds an admin
  /// token, and "not in the binary" cannot.
  package static var all: [MountedGroup] {
    [
      MountedGroup(security),
      // The richer alert shape. Additive because v1's is frozen at the reference's six keys.
      MountedGroup(alerts),
      // A client asking what this server is entitled to must get an answer whether or not
      // a license exists: the unlicensed answer is what lets it hide a paid feature.
      MountedGroup(subscription),
      // What a client may offer, answered on every server for the same reason: the server
      // missing a helper, chat.db or a license is the one that most needs to say so.
      MountedGroup(capabilities),
      MountedGroup(contactList),
      MountedGroup(contactAvatar),
      MountedGroup(chatPinning),
      MountedGroup(chatTyping),
      MountedGroup(chatContactSharing),
      MountedGroup(stickers),
      MountedGroup(stickerLibrary),
      MountedGroup(genmoji),
      MountedGroup(sendLater),
      MountedGroup(polls),
      MountedGroup(appMessages),
      MountedGroup(webhookEditing),
      MountedGroup(chatControls),
      MountedGroup(contactCard),
      MountedGroup(cloudSync),
      MountedGroup(findMy, .findMy),
      MountedGroup(findMySharing, .findMyLocationSharing),
      // Behind the FaceTime switches, which apply live, so gated rather than mounted.
      MountedGroup(faceTime),
      MountedGroup(faceTimeIncoming),
      // Behind the MCP service, which starts and stops live, so gated rather than mounted.
      MountedGroup(mcp),
      MountedGroup(auth, .tokenAuth),
      // Hydration is only meaningful to a client on reference-v2 or sealed-v2.
      MountedGroup(hydration, .nonLegacyCodec),
    ]
  }
}
