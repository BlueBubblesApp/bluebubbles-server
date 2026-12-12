//  PushHandlers
//  Controllers for FCM device registration and client configuration.

import BBCore
import BBHTTPAPI
import BBInterfaces
import BBRouteContract
import BBSerialization
import Foundation

package enum PushHandlers {

  package static func register(
    into registry: inout HandlerRegistry,
    context: some DeviceDirectoryProviding & PushCredentialProviding
  ) {
    registry.register(.fcmRegisterDevice) { request in
      let values = try request.values()
      // Both REQUIRED by the v1 validator (`required|string`), so a request reaching this
      // line carries both as non-blank strings; `require` keeps that true if the rule set
      // ever changes. Nothing else is read: a token sent under another key is refused by
      // that validator before this runs.
      let token = try values.require(FcmRegisterDeviceInput.identifier)
      let name = try values.require(FcmRegisterDeviceInput.name)
      try await context.deviceDirectory.register(name: name, identifier: token)
      // The message and nothing else, as the reference sends. Echoing the registration
      // back was ours to add and ours to remove.
      return .data(nil)
    }

    /// The Firebase client configuration: the `google-services.json` itself, as
    /// `PushInterface.clientConfiguration` reads it.
    registry.register(.fcmClientConfig) { _ in
      // 404, not 503. A 503 is the better description (the server is fine, a thing it
      // needs was never uploaded) but the reference answers `NotFound` here, and a
      // client branching on the status sees a retryable outage where the reference tells
      // it to go and configure Firebase.
      guard
        let config = try await PushInterface.clientConfiguration(
          credentials: context.pushCredentials)
      else {
        throw NotFound(ReferenceMessages.googleServicesNotFound)
      }
      return .data(config)
    }
  }
}
