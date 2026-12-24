//  FeatureConditions
//  What the app's features cards assess each capability against, read off the followed
//  Private API runtime.
//
//  The cards and `GET /api/v2/server/capabilities` decide every row with the same
//  `CapabilityConditions`, so they agree; this is the app's half, which builds the value from
//  what the settings page already follows. Two decisions live here rather than on a view:
//
//  - **Before the runtime has a state, the page's presence answers.** While the Private API
//    service is starting there is no runtime to follow, and `PrivateAPIPresence` treats that
//    second as connected so the page does not accuse anyone of a broken setup. The rows follow
//    the same answer, every helper connected and no report, which is the version table's
//    prediction; once the runtime reports, its connected helpers and the Messages helper's
//    report replace it.
//  - **The helper's report is about this Mac.** The subscription page asks about whichever
//    release its reader picks, and a measurement of the running Messages says nothing about
//    another release, so the report is dropped for any release but this one.

import BBPrivateAPI
import BBPrivateAPICatalog
import BBPrivateAPIContract

extension CapabilityConditions {

  /// The conditions for `macOSMajor`, from the page's presence and the runtime's state.
  ///
  /// - Parameters:
  ///   - runningMacOSMajor: this Mac's release, the only one the helper's report describes.
  package init(
    macOSMajor: Int, presence: PrivateAPIPresence, state: PrivateAPIRuntime.State?,
    runningMacOSMajor: Int = PrivateAPICapability.currentMacOSMajor
  ) {
    let connected: Set<HelperHost> =
      state?.connectedProcesses ?? (presence == .connected ? Set(HelperHost.allCases) : [])
    self.init(
      macOSMajor: macOSMajor, connectedHelpers: connected,
      helperReport: macOSMajor == runningMacOSMajor ? state?.capabilityReport : nil)
  }
}
