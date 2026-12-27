//  FaceTimeBridge
//  FaceTime against TelephonyUtilities, from inside FaceTime.app.
//
//  WHERE THIS RUNS, AND WHY IT IS A DIFFERENT HOST
//  The Messages helper runs inside Messages.app and drives IMCore. FaceTime's call machinery
//  (`TUCallCenter`, `TUConversationManagerXPCClient`) is registered with the call daemons by
//  **FaceTime.app**, not Messages, so these calls only mean anything from inside
//  `com.apple.FaceTime`. This is a separate dylib, injected into FaceTime.app with its own
//  socket in FaceTime's container, and the server routes FaceTime actions to that connection
//  by the action's type. `FaceTimeHelperBridge` is its conformance to `FaceTimeControl`.
//
//  THE FINDING THIS FILE IS BUILT AROUND (docs/headers/FACETIME.md)
//  The shipping Objective-C FaceTime helper "almost never works," and the reason is not the
//  selectors; it is the XPC client lifecycle. `TUConversationManagerXPCClient` has no
//  `sharedInstance`; it must be REGISTERED and have its INITIAL STATE fetched before
//  `activeConversations` / `activatedConversationLinks` are real, and it must re-register when
//  the daemon says so. That helper `alloc/init`s a throwaway client inline on every call
//  and reads immediately, so those collections are empty and completions are torn down before
//  they fire. This file holds ONE long-lived client instead, registered and state-synced, and
//  `FaceTimeBridge+Client.swift` drives everything through it.
//
//  ONE FILE PER FLOW. This file declares the enum and every piece of static state the flows
//  share (the client, the idle camera's watch, the event emitter). Each `FaceTimeBridge+*`
//  file is one flow's functions: `+Client` (registration and the host guard), `+IdlePreview`
//  (the camera injection turns on), `+Links` (Flow A), `+Calls` (Flows B and C, and reading
//  a call), `+CallStatus` (announcing a call's status changes), `+Members`, `+Alerts`,
//  `+LinkInvalidation`, and `+Plumbing` (the call center, handles and the bounded completion
//  wait every flow goes through).
//
//  UNTESTABLE HERE. Every call below needs FaceTime.app running with the dylib injected, which
//  needs SIP off; it cannot run under `swift test`. `IMCoreRuntime` keeps a moved selector
//  from crashing the host; `IMCoreSelectorTests` pins the selector names against the live
//  runtime. Behavior is validated on a real Mac.

import AppKit
import BBPrivateAPIContract
import Foundation
import HelperObjC
import HelperShared
import ObjectiveC
import os

@MainActor
enum FaceTimeBridge {

  // MARK: - The idle camera's watch

  /// Whether the background watchdog is scheduled.
  static var isWatching = false

  /// How long the next check waits. Doubles after each quiet one.
  static var pollInterval = shortestPollInterval
  /// Consecutive checks that found nothing to stop.
  static var quietPolls = 0

  static let shortestPollInterval: TimeInterval = 2
  static let longestPollInterval: TimeInterval = 60
  /// Quiet checks before the watch stops altogether and waits for an activation change.
  static let quietPollsBeforeStopping = 8

  /// Whether FaceTime has had a preview frame in this process. See `mayStopPreview`.
  static var hasReceivedFirstPreviewFrame = false
  /// When the helper stops waiting for that frame before stopping a preview.
  static var firstFrameWaitEnds = Date.distantPast

  // MARK: - The long-lived conversation client

  /// The one registered `TUConversationManagerXPCClient`, held for the helper's lifetime.
  ///
  /// This is the whole fix. It is created once, registered and its initial state fetched,
  /// with no delegate installed (`performClientSetup` says why); every link and member
  /// operation goes through it. Reading it
  /// before it has initial state returns empty collections, which is exactly the bug the
  /// throwaway-per-call approach ships, so `ensureClient()` blocks new callers only until
  /// the first registration completes, then reuses it.
  static var conversationClient: AnyObject?
  static var clientReady = false
  /// Incremented on every `CSDConversationManagerClientsShouldConnectNotification` so a setup
  /// task that was mid-flight when the daemon cycled cannot mark the stale registration ready.
  static var reconnectEpoch: UInt64 = 0
  /// Darwin `notify_register_dispatch` token for daemon reconnect announcements.
  static var reconnectNotifyToken: Int32 = -1
  /// The registration in flight, so concurrent callers wait on one rather than racing.
  ///
  /// `Task<Void, …>`, not `Task<AnyObject, …>`: an IMCore object is not `Sendable`, and it
  /// does not need to cross anything here — everything on this type is main-actor isolated,
  /// so a waiter reads `conversationClient` itself once the task completes.
  static var clientSetup: Task<Void, any Error>?

  // MARK: - Call status

  /// The status last announced for each live call, so a status is announced once however
  /// many notifications carry it. See `FaceTimeBridge+CallStatus.swift`.
  static var announcedStatus: [String: FaceTimeCallStatus] = [:]

  // MARK: - Events

  /// Where event frames go. Connected by `FaceTimeHelperMain` from the dylib constructor's
  /// thread before the socket connects; the threading is `HelperEventEmitter`'s, shared with
  /// the Messages helper.
  nonisolated static let emitter = HelperEventEmitter()

  /// Emits an event frame to the server, or drops it if nothing is listening yet.
  nonisolated static func emit(_ event: HelperEvent) {
    emitter.emit(event)
  }
}
