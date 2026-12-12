//  ViewDoors
//  What a shared component takes instead of `AppModel`: a value, and the verbs it offers.
//
//  A component handed the root model can read anything on it, so its type says nothing about
//  what it needs, a test or a preview cannot build it without a live server, and a change
//  anywhere on the model is a change it might depend on. `ServerStoppedNotice` needed the
//  phase and the Start button; it took the whole model, and so did every list page that
//  embeds it. Each value here is what one family of components reads, built by `AppModel`
//  from its own state, so the component says what it uses and a preview builds it from a
//  phase and an empty closure.
//
//  Live state is READ THROUGH A CLOSURE, called in the child's body, never copied into the
//  value by the parent. A copy would be as fresh as the parent's last pass, and a parent need
//  not re-render when the phase moves: a sheet's content is one such place. Read in the
//  child's body, the observable state behind the closure is followed by the child itself.

import BBServiceKit
import BlueBubblesAppCore
import SwiftUI

/// Where the server is, and the one action a stopped notice offers.
@MainActor
struct ServerControl {
  private let readPhase: @MainActor () -> ServerPhase
  /// The phase's `ServerPrimaryAction`, carried out; see `AppModel.performPrimaryAction`.
  let performPrimaryAction: @MainActor () async -> Void

  init(
    phase: @escaping @MainActor () -> ServerPhase,
    performPrimaryAction: @escaping @MainActor () async -> Void
  ) {
    readPhase = phase
    self.performPrimaryAction = performPrimaryAction
  }

  /// Read where it is drawn, so the view drawing it follows the phase.
  var phase: ServerPhase { readPhase() }

  /// A control that does nothing, for a preview.
  static func inert(_ phase: ServerPhase) -> ServerControl {
    ServerControl(phase: { phase }, performPrimaryAction: {})
  }
}

/// Whether an integration is on, and the two ways out of it being off: turning it on where
/// the person noticed, and opening its page.
struct FeatureControl {
  let isEnabled: @MainActor (ServiceManifest) -> Bool
  /// Flips the integration's switch; see `IntegrationsModel.toggle`. Offered only while it
  /// is off, so the flip turns it on.
  let toggle: @MainActor (ServiceManifest) async -> Void
  let open: @MainActor (ServiceIdentifier) -> Void

  /// Every feature on and nothing to do, for a preview.
  static var inert: FeatureControl {
    FeatureControl(isEnabled: { _ in true }, toggle: { _ in }, open: { _ in })
  }
}

/// The address a person types into a client, and why there may be none to show.
struct ShareableAddress: Equatable {
  /// Empty when there is nothing to hand over; see `AppModel.addressToShare`.
  let address: String
  let reachability: APIReachability
}

extension AppModel {

  var serverControl: ServerControl {
    ServerControl(
      phase: { [weak self] in self?.phase ?? .idle },
      performPrimaryAction: { [weak self] in await self?.performPrimaryAction() })
  }

  var featureControl: FeatureControl {
    FeatureControl(
      isEnabled: { [integrations] in integrations.isEnabled($0) },
      toggle: { [integrations] in await integrations.toggle($0) },
      open: { [weak self] in self?.navigate(to: .service($0)) })
  }

  var shareableAddress: ShareableAddress {
    ShareableAddress(address: addressToShare, reachability: apiReachability)
  }
}
