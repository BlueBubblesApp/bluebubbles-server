//  HelperCapabilityProbe
//  Which of the contract's `HelperCapability`s resolve in the process this helper runs in.
//
//  The answer rides the registration `ping`, the same way the observation rung does: the
//  socket is the one channel out of an injected helper that is known to work. The server then
//  gates a version-dependent feature on what this Messages actually has, rather than on a
//  release number that predicts it.
//
//  Only names are looked up: `NSClassFromString`, and whether instances (or the class) answer
//  a selector. Nothing is called, so this cannot disturb the host, and it is safe on any
//  thread. It runs when the handshake is written, which in the Messages helper is after
//  launch, so the frameworks the evidence lives in (IMCore, ChatKit) are loaded.

import BBPrivateAPIContract
import Foundation

package enum HelperCapabilityProbe {

  /// Every capability's answer, in the registration's form.
  package static func report() -> [String: Bool] {
    HelperCapabilityReport(
      resolved: Dictionary(
        uniqueKeysWithValues: HelperCapability.allCases.compactMap { capability in
          resolves(capability.evidence).map { (capability, $0) }
        })
    ).wire
  }

  /// Whether `evidence` holds here, or nil when it is not something a lookup can answer.
  package static func resolves(_ evidence: CapabilityEvidence) -> Bool? {
    switch evidence {
    case .classExists(let name):
      return IMCoreRuntime.lookUpClass(name) != nil
    case .selectorExists(let selector, let className):
      return responds(className, to: [selector])
    case .anySelectorExists(let selectors, let className):
      return responds(className, to: selectors)
    case .notVisibleInHeaders:
      return nil
    }
  }

  private static func responds(_ className: String, to selectors: [String]) -> Bool {
    guard let type = IMCoreRuntime.lookUpClass(className) else { return false }
    return selectors.contains {
      IMCoreRuntime.instancesRespond(type, to: $0) || IMCoreRuntime.responds(type, to: $0)
    }
  }
}
