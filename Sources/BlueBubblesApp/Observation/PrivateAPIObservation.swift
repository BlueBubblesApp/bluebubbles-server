//  PrivateAPIObservation
//  What the settings page draws for the Private API, from the runtime's followed state.
//
//  The runtime is published into the container by `PrivateAPIGatedService` when that service
//  starts and withdrawn when it stops, and the container announces each change;
//  `ServiceStateModel` follows that announcement and the runtime it names. This is the answer
//  a page reads off it.

import BBBuiltIns
import BBPrivateAPI
import BBPrivateAPICatalog
import BBServiceKit
import BlueBubblesAppCore

extension AppModel {

  /// The three states the settings page draws, from the followed runtime.
  ///
  /// With no runtime to follow the answer depends on why. The service is still starting:
  /// treated as connected, so the page does not accuse the user of a broken setup for the
  /// second before it knows. Anything else: the service declined, which is the Private API
  /// being off.
  var privateAPIPresence: PrivateAPIPresence {
    if let state = serviceState.privateAPIState {
      return PrivateAPIPresence(outcome: state.outcome, isConnected: state.isConnected)
    }
    if case .starting? = serviceState.health(BuiltInManifests.ID.privateAPI) { return .connected }
    return .notEnabled
  }

  /// What the features cards assess each capability against for `macOSMajor`: the same
  /// conditions `GET /api/v2/server/capabilities` decides from, built from the followed runtime.
  func featureConditions(on macOSMajor: Int) -> CapabilityConditions {
    CapabilityConditions(
      macOSMajor: macOSMajor, presence: privateAPIPresence, state: serviceState.privateAPIState)
  }

  /// Whether SIP stands in the way, from the permission state the model already follows.
  var privateAPIPrerequisite: PrivateAPIPrerequisite {
    PrivateAPIPrerequisite(configuration: permissions.systemIntegrity)
  }
}
