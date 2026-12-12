//  BBPrivateAPIContract: HelperHost
//  The apps a helper is injected into, as one type, and the names carried on their
//  injection environment.
//
//  A closed enum rather than a bundle-identifier `String`, because a string can name an app
//  no helper is written for and a misspelled one compiles: routing a request, keying an
//  injector, reading a registration and publishing the enabled helpers all take this type.
//  What differs between the two apps (the name a person reads, the container the socket
//  lives in, the dylib, the injection environment) is a property of the case, so no site
//  rebuilds a table of its own that could disagree with another.
//
//  The RAW VALUE is the app's bundle identifier and is the wire: a helper's registration
//  ping names its host by it, and log lines print it. It never changes.
//
//  Foundation only: this is compiled into Messages.app and FaceTime.app.

import Foundation

/// An app a helper is injected into.
package enum HelperHost: String, CaseIterable, Sendable, Comparable {
  case messages = "com.apple.MobileSMS"
  case faceTime = "com.apple.FaceTime"

  /// The app's bundle identifier: what the registration ping carries and the sandbox
  /// container is named after.
  package var bundleIdentifier: String { rawValue }

  /// The app's name as a person reads it, in an alert or a health reason.
  package var displayName: String {
    switch self {
    case .messages: "Messages"
    case .faceTime: "FaceTime"
    }
  }

  /// The helper dylib's file name without its extension, as a bundle ships it.
  package var helperLibraryName: String {
    switch self {
    case .messages: "libBlueBubblesHelper"
    case .faceTime: "libBlueBubblesFaceTimeHelper"
    }
  }

  /// The app's sandbox container data directory; see `SocketLocation`.
  package var container: String { SocketLocation.container(for: bundleIdentifier) }

  /// The socket this app's helper connects to, inside its own container.
  package var socketPath: String { SocketLocation.privateAPISocket(for: self) }

  /// The variables this app's helper reads from its environment at load time.
  ///
  /// Only the ones THIS host reads: only FaceTime has a camera to leave running, so a
  /// FaceTime variable set on Messages would be one nothing reads.
  package func injectionEnvironment(faceTimeIdleCameraOff: Bool) -> [String: String] {
    switch self {
    case .messages: [:]
    case .faceTime: [HelperEnvironment.faceTimeIdleCameraOff: faceTimeIdleCameraOff ? "1" : "0"]
    }
  }

  /// Ordered by bundle identifier, so a list of hosts reads the same on every run.
  package static func < (lhs: HelperHost, rhs: HelperHost) -> Bool {
    lhs.rawValue < rhs.rawValue
  }
}

/// Names carried on the injected app's environment.
///
/// The injection environment is the only channel the helper can read at LOAD time: it runs
/// inside the target app's sandbox with no reach into the settings store, and its socket is
/// not connected yet. Declared in the CONTRACT because both sides read it: the server sets it
/// when relaunching the app, the helper reads it in its constructor.
package enum HelperEnvironment {
  /// "1" or "0": whether the FaceTime helper keeps FaceTime's camera off while FaceTime is
  /// in the background. Absent means ON, matching the setting's default, so a helper injected
  /// by an older server does not leave a camera running because a variable was missing.
  package static let faceTimeIdleCameraOff = "BLUEBUBBLES_FACETIME_IDLE_CAMERA_OFF"
}
