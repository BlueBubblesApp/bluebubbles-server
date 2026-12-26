//  ChatFeatureSupportTests
//
//  A chat that cannot carry a scheduled message or a poll is refused as the caller's mistake,
//  before ChatKit is asked to build anything. What is pinned is which answers refuse: an
//  explicit no does, and a getter this macOS lacks does not, because the server has already
//  judged the release and a refusal here would blame the conversation for it.

import BBPrivateAPIContract
import Foundation
import Testing

@testable import BlueBubblesHelper

/// Answers both getters, as an iMessage chat and an SMS one do.
@objc(BBFeatureChat) private final class FeatureChat: NSObject {
  private let answer: Bool
  init(answer: Bool) { self.answer = answer }
  @objc(_supportsSendLater) func supportsSendLater() -> Bool { answer }
  @objc(_supportsPolls) func supportsPolls() -> Bool { answer }
}

/// Has neither getter.
@objc(BBFeaturelessChat) private final class FeaturelessChat: NSObject {}

@Suite("What a chat can carry")
struct ChatFeatureSupportTests {

  static let features: [IMChat.Feature] = [.sendLater, .polls]

  @Test("A chat that says yes is let through", arguments: features)
  func supported(_ feature: IMChat.Feature) throws {
    try IMChat(FeatureChat(answer: true)).require(feature)
  }

  /// `isCallerError` is what the server turns into a 400 rather than a 500.
  @Test("A chat that says no is refused as the caller's mistake", arguments: features)
  func unsupported(_ feature: IMChat.Feature) {
    let error = #expect(throws: PrivateAPIError.self) {
      try IMChat(FeatureChat(answer: false)).require(feature)
    }
    #expect(error == .invalidRequest(feature.refusal))
    #expect(error?.isCallerError == true)
  }

  @Test("A getter this macOS lacks refuses nothing", arguments: features)
  func unanswered(_ feature: IMChat.Feature) throws {
    try IMChat(FeaturelessChat()).require(feature)
  }
}
