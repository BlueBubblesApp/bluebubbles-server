//  CompletionBridge
//  The one place a helper builds an Objective-C completion block, hands it to IMCore or
//  TelephonyUtilities, and waits for it.
//
//  A completion block is the most dangerous argument a helper passes, because its arity is a
//  promise the compiler cannot check. The header dumps record a block parameter as
//  `id /* block */`, which says nothing about what the callee will call it with, and the two
//  ways of getting it wrong are not symmetric:
//
//    - Declaring FEWER parameters than the callee passes is harmless: the extra arguments sit
//      in registers nobody reads.
//    - Declaring MORE reads an uninitialized register AS AN OBJECT, and Swift retains it:
//      `swift_unknownObjectRetain` on a value that is not a pointer, which is `SIGSEGV` or
//      `EXC_ARM_PAC_FAIL` and takes the host app with it. Measured in FaceTime: a crash
//      report naming the one-argument thunk, from `registerWithCompletionHandler:` during a
//      cold start.
//
//  So a block is declared only here, by a `CompletionShape`, and the shape that reads nothing
//  is the default. The answer comes back through `ResumeOnce` as a value, never through a box
//  the callee's queue writes into while the caller reads it, and every wait is bounded.
//  Two SwiftLint rules in `.swiftlint.yml` refuse `@convention(block)` and `unsafeBitCast(`
//  anywhere else under `Helper/`, and this file is their excluded path.
//
//  Each block is `@Sendable`: it runs on whatever queue the callee chose, and a block that
//  inherited its caller's actor would be a promise about which thread it runs on that the
//  callee does not keep. It touches nothing but the latch, which is `Sendable`.

import BBPrivateAPIContract
import Foundation

/// An Objective-C object handed across an isolation boundary: a completion's result, a
/// notification's object, a listener callback's argument.
///
/// `@unchecked` for exactly one reason: it is IMMUTABLE. It is built once where the object
/// arrives and only read after the hand-over (a latch's lock, or a hop to the main queue);
/// nothing writes to it on two threads. The object's own thread rules are its owner's, and
/// every reader here touches it on the actor it was handed to.
package struct IMCoreObject: @unchecked Sendable {
  package let object: AnyObject?

  package init(_ object: AnyObject?) { self.object = object }
}

/// The parameters a completion block is DECLARED with. It has to match what the callee
/// passes, or err on the side of fewer; see the header.
package enum CompletionShape: Sendable {
  /// `^{}`, or any completion whose arguments nobody reads.
  case none
  /// `^(id result)`.
  case object
  /// `^(NSError *error)`.
  case error
  /// `^(id result, NSError *error)`.
  case objectAndError
  /// `^(BOOL success, NSError *error)`. A `BOOL` read as an object pointer would be
  /// misread for the same reason a missing argument is, so it is its own shape.
  case successAndError
}

/// How a wait on a completion ended: the only way to tell a completion that fired from a
/// callee that never answered, since both return control to the caller.
package enum CompletionOutcome: Sendable {
  case completed
  case timedOut
  /// The call could not be made (the invoke threw), or its connection failed before the
  /// completion could fire.
  case failed(any Error)

  package var didComplete: Bool {
    if case .completed = self { return true }
    return false
  }

  /// Throws unless the completion actually fired. For a step whose absence makes every
  /// later call wrong, such as registering a conversation client.
  package func require(_ selector: String) throws {
    switch self {
    case .completed:
      return
    case .timedOut:
      throw PrivateAPIError.timedOut(method: selector)
    case .failed(let reason):
      throw PrivateAPIError.rejectedByMessages(reason: "\(selector) failed: \(reason)")
    }
  }
}

/// What a completion handed back.
package struct CompletionReply: Sendable {
  package var outcome: CompletionOutcome
  /// The `BOOL` of a `.successAndError` completion; false for every other shape.
  package var success: Bool
  private var result: IMCoreObject
  private var errorObject: IMCoreObject

  /// The result object, for the shapes that have one.
  package var object: AnyObject? { result.object }
  /// The completion's own error object, if it passed one.
  package var error: AnyObject? { errorObject.object }

  package init(
    outcome: CompletionOutcome, object: AnyObject? = nil, success: Bool = false,
    error: AnyObject? = nil
  ) {
    self.outcome = outcome
    self.success = success
    self.result = IMCoreObject(object)
    self.errorObject = IMCoreObject(error)
  }

  /// A sentence for a failure message: the completion's own error, or why there was no
  /// completion to give one. Nil when the completion fired without an error, and on a
  /// timeout, where the caller's own wording ("returned no link", "probably stale") is the
  /// better account.
  package var failure: String? {
    if let error = error as? NSError { return error.localizedDescription }
    if case .failed(let reason) = outcome { return "call failed: \(reason)" }
    return nil
  }
}

/// A call whose completion has been handed to the callee and not yet waited for.
package struct PendingCompletion: Sendable {
  let latch: ResumeOnce<CompletionReply>

  /// Waits for the completion, or for `timeout`, whichever is first.
  @discardableResult
  package func wait(timeout: Duration = .seconds(20)) async -> CompletionReply {
    await latch.wait(timeout: timeout, onTimeout: CompletionReply(outcome: .timedOut))
  }
}

package enum CompletionBridge {

  /// Invokes `selector` on `target` with `leading` and a completion block declared as `shape`
  /// appended, and answers what to wait on. Throws when the invoke throws, so a selector
  /// this macOS lacks reaches the caller as the `IMCoreLookupError` it is.
  ///
  /// Synchronous, so the invoke runs in the caller's isolation (Messages' and FaceTime's
  /// frameworks assert the main queue) and can sit inside a synchronous error translation.
  /// `latch` is for a caller with a second way to finish the wait, such as an XPC proxy's
  /// error handler; it receives the completion's reply.
  package static func start(
    _ target: AnyObject,
    _ selector: String,
    leading: [Any] = [],
    shape: CompletionShape = .none,
    finishing latch: ResumeOnce<CompletionReply> = ResumeOnce()
  ) throws -> PendingCompletion {
    try IMCoreRuntime.invoke(target, selector, leading + [block(shape, finishing: latch)])
    return PendingCompletion(latch: latch)
  }

  /// `start`, then the wait, with a failed invoke folded into the reply's outcome.
  ///
  /// `isolation` keeps the invoke in the caller's isolation: a plain `async` function would
  /// run it on the cooperative pool, off the main thread a `@MainActor` caller is on.
  @discardableResult
  package static func call(
    _ target: AnyObject,
    _ selector: String,
    leading: [Any] = [],
    shape: CompletionShape = .none,
    timeout: Duration = .seconds(20),
    isolation: isolated (any Actor)? = #isolation
  ) async -> CompletionReply {
    let pending: PendingCompletion
    do {
      pending = try start(target, selector, leading: leading, shape: shape)
    } catch {
      return CompletionReply(outcome: .failed(error))
    }
    return await pending.wait(timeout: timeout)
  }

  /// The block itself, as the object the invocation bridge takes. `BBInvoke` copies it to
  /// the heap off the method's own `@?` declaration; see HelperObjC.
  private static func block(
    _ shape: CompletionShape, finishing latch: ResumeOnce<CompletionReply>
  ) -> AnyObject {
    switch shape {
    case .none:
      let block: @convention(block) @Sendable () -> Void = {
        latch.finish(CompletionReply(outcome: .completed))
      }
      return unsafeBitCast(block, to: AnyObject.self)
    case .object:
      let block: @convention(block) @Sendable (AnyObject?) -> Void = { value in
        latch.finish(CompletionReply(outcome: .completed, object: value))
      }
      return unsafeBitCast(block, to: AnyObject.self)
    case .error:
      let block: @convention(block) @Sendable (AnyObject?) -> Void = { error in
        latch.finish(CompletionReply(outcome: .completed, error: error))
      }
      return unsafeBitCast(block, to: AnyObject.self)
    case .objectAndError:
      let block: @convention(block) @Sendable (AnyObject?, AnyObject?) -> Void = {
        value, error in
        latch.finish(CompletionReply(outcome: .completed, object: value, error: error))
      }
      return unsafeBitCast(block, to: AnyObject.self)
    case .successAndError:
      let block: @convention(block) @Sendable (Bool, AnyObject?) -> Void = { success, error in
        latch.finish(CompletionReply(outcome: .completed, success: success, error: error))
      }
      return unsafeBitCast(block, to: AnyObject.self)
    }
  }
}
