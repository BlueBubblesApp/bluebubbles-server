//  FaceTimeBridge+Plumbing
//  What every flow shares: the call center, building a `TUHandle` from an address, and
//  reading a collection. A completion-based TelephonyUtilities call goes through
//  `CompletionBridge.call`, which declares the block at the arity the callee passes.
//
//  One flow's worth of `FaceTimeBridge`. The static state it reads and writes is declared
//  in `FaceTimeBridge.swift`, beside the enum.

import BBPrivateAPIContract
import Foundation
import HelperShared

extension FaceTimeBridge {

  // MARK: - Plumbing

  static func callCenter() throws -> AnyObject {
    // Not a default: a missing call center is thrown below as `unavailableOnThisOS`.
    guard let center = try? IMCoreRuntime.sharedInstance(ofClass: "TUCallCenter") else {
      throw PrivateAPIError.unavailableOnThisOS(
        method: "FaceTime",
        requires: "TUCallCenter (is the helper in FaceTime.app?)"
      )
    }
    return center
  }

  /// `+[TUHandle handleWithValue:]`-style construction from an address. TelephonyUtilities
  /// exposes several normalized constructors; `handleWithDestinationID:` takes a raw
  /// address, which is what a client sends.
  /// Builds a `TUHandle` from a plain address, using the NORMALIZED constructors.
  ///
  /// NOT `handleWithDestinationID:`. MEASURED on macOS 26.5.2: that one mangles the address
  /// into an opaque token: `person@example.com` became
  /// `<TUHandle type=EmailAddress, value=u:Ml4lbkVH2eOd+pR0, normalizedValue=(null)>`, and
  /// the call center then refuses the dial with `TUDialRequestErrorDomain error 11`. It
  /// expects a destination URI, not a bare address.
  ///
  /// The normalized constructors keep the real value and populate `normalizedValue`, which
  /// is what the dial path matches on. Email and phone have separate ones, so the address is
  /// classified first; phone numbers need a country code for normalization.
  static func makeHandle(_ address: String) -> AnyObject? {
    guard let type = IMCoreRuntime.lookUpClass("TUHandle") else { return nil }
    let handleClass = type as AnyObject

    if address.contains("@") {
      if let handle = IMCoreRuntime.readObject(
        handleClass, "normalizedEmailAddressHandleForValue:", address
      ) {
        return handle
      }
    } else {
      // The current region's code, so `+1…` and a local-format number both normalize.
      let region = Locale.current.region?.identifier ?? "US"
      if let handle = IMCoreRuntime.readObject(
        handleClass, "normalizedPhoneNumberHandleForValue:isoCountryCode:", address, region
      ) {
        return handle
      }
    }

    // Generic normalization, then the destination-URI form, as fallbacks: better a
    // rejected dial than no handle at all.
    if let handle = IMCoreRuntime.readObject(
      handleClass, "normalizedGenericHandleForValue:", address
    ) {
      return handle
    }
    return IMCoreRuntime.readObject(handleClass, "normalizedHandleWithDestinationID:", address)
  }

  static func collection(_ value: AnyObject?) -> [AnyObject] {
    guard let value else { return [] }
    if let array = value as? [AnyObject] { return array }
    if let set = value as? NSSet { return set.allObjects as [AnyObject] }
    return []
  }
}
