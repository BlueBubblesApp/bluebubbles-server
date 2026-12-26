//  IMCoreRuntime
//  Safe dynamic dispatch against IMCore's private classes.
//
//  IMCore ships no headers. The shipping Objective-C helper gets around that with a
//  hand-maintained header dump, which is why it accumulates a new set every macOS release and
//  why a class or selector that moved shows up as a link error at build time. That trade is
//  wrong for a helper injected into someone else's process: a link error is a helper that
//  will not load, and a load failure is invisible: dyld declines the insert and Messages
//  starts normally without it.
//
//  So everything here is looked up at RUNTIME and checked before it is called. A selector
//  that moved degrades to a clear `unavailableOnThisOS`, naming the selector, on the one
//  method that needed it. Everything else keeps working.
//
//  That difference is the observation ladder (`docs/OBSERVATION_LADDER.md`) applied to calls
//  rather than events: fail one feature loudly, never the process.
//
//  **`objc_msgSend` cannot be called from Swift.** Its signature depends on the method being
//  called, and Swift has no variadic C calling convention. Everything below therefore goes
//  through one of two doors: `perform(_:with:)` for the one shape it covers (object
//  arguments, an object or void back), and `NSInvocation` in the shim (`invoke`) for
//  everything else, scalars included.
//
//  See `docs/agents/private-api.md`.

import BBPrivateAPIContract
import Foundation
import HelperObjC
import ObjectiveC
import os

/// Why an IMCore call could not be made.
///
/// Each says what the runtime would not let this helper call, and why: most mean "this macOS
/// does not have it", which `privateAPIError(method:)` reports as `unavailableOnThisOS`.
package enum IMCoreLookupError: Error, CustomStringConvertible {
  case classMissing(String)
  /// An Objective-C protocol, such as an XPC service's interface, that no loaded image
  /// declares.
  case protocolMissing(String)
  case selectorMissing(class: String, selector: String)
  case unexpectedReturn(selector: String, expected: String)
  case argumentCountMismatch(selector: String, expected: Int, given: Int)
  case nonObjectReturn(selector: String, encoding: String)
  /// An argument `send` would pass as an object pointer is declared as something else.
  case nonObjectArgument(selector: String, index: Int, encoding: String)
  /// An Objective-C exception, caught at the boundary. Without the barrier this would not
  /// be an error at all; it would be `abort()` inside Messages.app.
  case raised(selector: String, reason: String)

  /// Whether this says the API is not there in the shape the helper was written against,
  /// rather than that an API which is there refused at run time. The first kind is what a
  /// macOS release changes; `privateAPIError(method:)` reports it as `unavailableOnThisOS`
  /// and the optional reads record it (`IMCoreRuntime.readObject` and its siblings).
  package var isAbsentFromThisOS: Bool {
    switch self {
    case .classMissing, .protocolMissing, .selectorMissing, .argumentCountMismatch,
      .nonObjectReturn, .nonObjectArgument:
      true
    case .raised, .unexpectedReturn:
      false
    }
  }

  /// Whether the NAME is what is absent (the class, protocol or selector), as opposed to a
  /// selector that is there in a different shape. Only this kind can be an expected answer
  /// (`IMCoreRuntime.Absence.expected`): a getter whose return type changed is a getter the
  /// helper can no longer read correctly, wherever it is asked.
  package var isNameMissing: Bool {
    switch self {
    case .classMissing, .protocolMissing, .selectorMissing: true
    default: false
    }
  }

  /// The contract's answer for this failure, naming the operation that needed it.
  ///
  /// One mapping, used by `IMCoreBridge.translating` and by both dispatchers, so a moved
  /// selector reads the same whichever path met it. `method` is what the client asked for
  /// (a bridge method or a wire action), which is the half the lookup itself cannot know.
  ///
  /// Split by whether the API itself is the problem. A missing class or selector, or one
  /// whose shape changed, is `unavailableOnThisOS`: asking again on this macOS gets the same
  /// answer. An exception IMCore raised, or a value it returned that was not the kind
  /// expected, is a refusal at run time from an API that is there, and reporting it as
  /// "unavailable on this macOS" sent people looking for a release note about a selector
  /// that had not moved.
  package func privateAPIError(method: String) -> PrivateAPIError {
    isAbsentFromThisOS
      ? .unavailableOnThisOS(method: method, requires: description)
      : .rejectedByMessages(reason: "\(method): \(description)")
  }

  package var description: String {
    switch self {
    case .classMissing(let name):
      "IMCore class \(name) is not present on this macOS"
    case .protocolMissing(let name):
      "protocol \(name) is not present on this macOS"
    case .selectorMissing(let className, let selector):
      "\(className) does not respond to \(selector) on this macOS"
    case .unexpectedReturn(let selector, let expected):
      "\(selector) did not return \(expected)"
    case .argumentCountMismatch(let selector, let expected, let given):
      "\(selector) takes \(expected) argument(s), not \(given)"
    case .nonObjectReturn(let selector, let encoding):
      "\(selector) returns '\(encoding)', not an object; read it with a typed accessor"
    case .nonObjectArgument(let selector, let index, let encoding):
      "\(selector) argument \(index) is '\(encoding)', not an object; call it through invoke"
    case .raised(let selector, let reason):
      "\(selector) raised: \(reason)"
    }
  }
}

package enum IMCoreRuntime {

  // MARK: - Classes

  /// Looks up a class by name, caching only resolved hits.
  ///
  /// Cached because these are resolved on every call and `NSClassFromString` walks the
  /// runtime's class table each time. Misses are NOT cached: private frameworks such as
  /// Stickers and Polls can be loaded lazily via `dlopen` after an earlier probe returned
  /// nil, and caching `nil` permanently hid newly loaded classes for the rest of the process.
  package static func lookUpClass(_ name: String) -> AnyClass? {
    classCache.withLock { cache in
      if let cached = cache[name] { return cached }
      guard let resolved: AnyClass = NSClassFromString(name) else { return nil }
      cache[name] = resolved
      return resolved
    }
  }

  package static func requireClass(_ name: String) throws -> AnyClass {
    guard let resolved = lookUpClass(name) else {
      throw IMCoreLookupError.classMissing(name)
    }
    return resolved
  }

  private static let classCache = OSAllocatedUnfairLock<[String: AnyClass]>(initialState: [:])

  /// An Objective-C protocol by its runtime name, such as the interface an XPC service is
  /// reached through. The door for protocols as `requireClass` is for classes, so a name
  /// that resolves to nothing is the same `unavailableOnThisOS` a missing class is.
  ///
  /// A Swift `@objc` protocol is registered under its demangled name, the module and the
  /// protocol joined by a dot, which is how the header dumps print it.
  package static func requireProtocol(_ name: String) throws -> Protocol {
    guard let resolved = NSProtocolFromString(name) else {
      throw IMCoreLookupError.protocolMissing(name)
    }
    return resolved
  }

  // MARK: - Selectors and version ladders
  //
  // The ONLY place in the helper that turns a name into a `Selector` or asks the runtime
  // whether something answers one. Every call site names selectors as strings and asks
  // here, and `SelectorLookupPolicyTests` fails the build on a raw `NSSelectorFromString`,
  // `responds(to:)` or `class_getInstanceMethod` anywhere else in `Helper/`.
  //
  // Why one door: a version ladder ("newest selector first, fall back to the older one")
  // is the commonest shape in this helper, and with every ladder hand-written its
  // exhausted case is reported three different ways: `rejectedByMessages` (which reads
  // as "Messages refused, try again"), `unavailableOnThisOS` (which reads as "this macOS
  // will never do it"), or nothing at all. A missing selector is always the second, so the
  // `require…` forms below throw `IMCoreLookupError.selectorMissing`, which both helper
  // boundaries translate to `unavailableOnThisOS` (`IMCoreLookupError.privateAPIError(method:)`).

  /// Whether an object responds to a selector.
  ///
  /// Every call site checks this first. Sending an unrecognized selector raises an
  /// Objective-C exception, and an uncaught ObjC exception inside Messages.app terminates
  /// **Messages**, not just the helper; the user loses their app because we probed for a
  /// method that moved.
  package static func responds(_ target: AnyObject, to selectorName: String) -> Bool {
    target.responds(to: NSSelectorFromString(selectorName))
  }

  /// Whether INSTANCES of `type` respond to `selectorName`, asked of the class rather than
  /// of an instance.
  ///
  /// The version ladders that pick between two initializers need this: which initializer a
  /// release has is the question, and `create` never hands out an uninitialized object to
  /// ask it of. `class_getInstanceMethod` rather than `instancesRespond(to:)` because
  /// `AnyClass` is not `NSObject.Type`, and it walks the superclass chain the same way.
  package static func instancesRespond(_ type: AnyClass, to selectorName: String) -> Bool {
    class_getInstanceMethod(type, NSSelectorFromString(selectorName)) != nil
  }

  /// The first of `selectors` that `target` responds to, newest first by convention, or nil
  /// when this release has none of them.
  ///
  /// For a ladder whose exhausted case is a legitimate answer (an optional refresh, a
  /// best-effort setter). When running out means the feature cannot work here, use
  /// `requireResponding(_:among:)` so the failure is reported the one way it should be.
  package static func firstResponding(_ target: AnyObject, among selectors: [String]) -> String? {
    selectors.first { responds(target, to: $0) }
  }

  /// The first rung of a ladder whose rungs carry a value (usually the arguments that
  /// selector takes), or nil.
  package static func firstResponding<Value>(
    _ target: AnyObject, among rungs: [(String, Value)]
  ) -> (selector: String, value: Value)? {
    rungs.first { responds(target, to: $0.0) }.map { (selector: $0.0, value: $0.1) }
  }

  /// `selectorName`, or `selectorMissing` when `target` does not respond to it.
  package static func requireResponding(_ target: AnyObject, to selectorName: String) throws {
    _ = try requireResponding(target, among: [selectorName])
  }

  /// The first of `selectors` that `target` responds to, or `selectorMissing` naming every
  /// rung, so the report says what was looked for rather than only the newest spelling.
  @discardableResult
  package static func requireResponding(
    _ target: AnyObject, among selectors: [String]
  ) throws -> String {
    guard let found = firstResponding(target, among: selectors) else {
      throw missing(selectors, on: target)
    }
    return found
  }

  /// The first rung `target` answers, with its value, or `selectorMissing`.
  package static func requireResponding<Value>(
    _ target: AnyObject, among rungs: [(String, Value)]
  ) throws -> (selector: String, value: Value) {
    guard let found = firstResponding(target, among: rungs) else {
      throw missing(rungs.map(\.0), on: target)
    }
    return found
  }

  /// The first rung whose selector INSTANCES of `type` respond to, with its value, or
  /// `selectorMissing`: the initializer ladder, asked of the class for the reason
  /// `instancesRespond(_:to:)` gives.
  package static func requireInstancesResponding<Value>(
    _ type: AnyClass, among rungs: [(String, Value)]
  ) throws -> (selector: String, value: Value) {
    guard let found = rungs.first(where: { instancesRespond(type, to: $0.0) }) else {
      throw IMCoreLookupError.selectorMissing(
        class: NSStringFromClass(type), selector: rungs.map(\.0).joined(separator: " / "))
    }
    return (selector: found.0, value: found.1)
  }

  private static func missing(_ selectors: [String], on target: AnyObject) -> IMCoreLookupError {
    // `class_getName` of `object_getClass` names both an instance's class and, for a class
    // object asked about its class methods, the class itself (its metaclass shares the name).
    let owner = object_getClass(target).map { String(cString: class_getName($0)) } ?? "object"
    return .selectorMissing(class: owner, selector: selectors.joined(separator: " / "))
  }

  // MARK: - Sending

  /// Sends a selector taking zero, one or two OBJECT arguments, and returns an object (or nil
  /// for a void method).
  ///
  /// **Inside the exception barrier, like every call this file makes.** A raise from the
  /// callee is caught and thrown as `IMCoreLookupError.raised`. Without the barrier it
  /// unwinds through Swift frames, which killed the dispatch task without killing the
  /// process, so the action applied and the caller waited for a reply that never came.
  /// MEASURED: `_setDisplayName:` renamed the chat and then timed out. So a write through
  /// `send` is as safe as one through `invoke`; `IMCoreRuntimeBarrierPolicyTests` fails the
  /// build on a dispatch in this file that is not inside `guarding`.
  ///
  /// `perform` passes each argument as an object pointer, so this refuses, before calling,
  /// any selector whose declared shape `perform` would get wrong: the wrong number of
  /// arguments, an argument that is not an object, or a return that is not an object or
  /// void. Anything else goes through `invoke`, which writes each argument by its declared
  /// type.
  @discardableResult
  package static func send(
    _ target: AnyObject,
    _ selectorName: String,
    _ arguments: Any?...
  ) throws -> AnyObject? {
    try send(target, selectorName, arguments: arguments)
  }

  /// `send` with its arguments as an array, so `readObject` can forward its own.
  private static func send(
    _ target: AnyObject,
    _ selectorName: String,
    arguments: [Any?]
  ) throws -> AnyObject? {
    guard arguments.count <= 2 else {
      // Refused rather than truncated. Silently dropping a third argument would call
      // the method with garbage in that register.
      throw IMCoreLookupError.unexpectedReturn(
        selector: selectorName, expected: "at most two object arguments"
      )
    }

    // Arity is checked against the METHOD, not against `responds(to:)`.
    //
    // `responds(to:)` answers "does this selector exist", not "does it take the
    // arguments I am about to pass". Calling `sortedArrayUsingSelector:` with no
    // arguments passes whatever is in that register as a `SEL`, which aborts the
    // process. Inside Messages.app that terminates the user's Messages, and this is the
    // only place it can be caught, so it is checked on every call rather than trusted.
    //
    // The RETURN type is checked too, and this is not belt-and-braces. `perform` hands back
    // whatever the method returned as though it were an object pointer. For a method
    // returning `NSUInteger`, that "pointer" is the count, so `array.count` of 2 becomes
    // address 0x2, and the first message sent to it segfaults. `v` is allowed: a void
    // method called for its effect is a legitimate call; its RESULT is what must not be
    // touched (below).
    //
    // And each ARGUMENT's declared type: `perform` boxes a Swift `Int` or `Bool` as an
    // `NSNumber` and passes its POINTER, so a method declaring a scalar there reads an
    // address as the value: `false` arrives as true, a count as a large number. Nothing
    // crashes, which is what makes it worth refusing.
    let (selector, method) = try resolve(
      target, selectorName, arity: arguments.count, returning: objectReturns)
    try requireObjectArguments(method, selectorName, count: arguments.count)
    let returnsVoid = (returnEncoding(of: method) ?? "v") == "v"

    // UNMANAGED, with ownership matched to the Clang ARC method family.
    //
    // `perform` hands back an `Unmanaged` because ARC cannot know the callee's ownership
    // convention from a dynamic selector. Selectors in the `new`, `copy`, or `mutableCopy`
    // family (ignoring leading underscores, such as `-_newChatItems`) return a +1 retained
    // object, so `takeRetainedValue()` consumes that count without leaking; every other
    // selector returns +0, so `takeUnretainedValue()` retains it for Swift without
    // over-releasing inside the host app.
    let unmanaged: Unmanaged<AnyObject>? = try guarding(selectorName) {
      switch arguments.count {
      case 0: target.perform(selector)
      case 1: target.perform(selector, with: arguments[0])
      default: target.perform(selector, with: arguments[0], with: arguments[1])
      }
    }

    // A VOID method's result is never read, and reading it KILLS THE PROCESS on arm64e.
    //
    // `perform` hands back whatever is in the return register, and for a void method that
    // is undefined garbage: the previous call's leftovers. `takeUnretainedValue()` then
    // has ARC retain it, and `swift_unknownObjectRetain` on a value that is not a pointer
    // fails Pointer Authentication: `EXC_ARM_PAC_FAIL`, SIGKILL, the host app gone.
    //
    // Measured, on the host it matters in. Calling `-[AVConferencePreview stopPreview]`
    // from inside FaceTime.app killed FaceTime every time, with a crash report naming
    // `swift_unknownObjectRetain` under `IMCoreRuntime.send`. It presented as "FaceTime
    // quits whenever we touch the camera", which is why it was nearly mistaken for FaceTime
    // deciding to terminate itself. An encoding that cannot be read is treated as void, the
    // safe direction: the cost of not reading a result that existed is a nil, and the cost
    // of reading one that did not is the host.
    guard !returnsVoid else { return nil }
    if Self.selectorReturnsRetained(selectorName) {
      return unmanaged?.takeRetainedValue()
    }
    return unmanaged?.takeUnretainedValue()
  }

  /// Whether `selectorName` belongs to the Clang ARC `new`, `copy`, or `mutableCopy`
  /// method family (ignoring leading underscores), which returns a +1 retained object.
  package static func selectorReturnsRetained(_ selectorName: String) -> Bool {
    let trimmed = selectorName.drop(while: { $0 == "_" })
    for prefix in ["new", "copy", "mutableCopy"] {
      guard trimmed.hasPrefix(prefix) else { continue }
      let nextIndex = trimmed.index(trimmed.startIndex, offsetBy: prefix.count)
      if nextIndex == trimmed.endIndex { return true }
      let next = trimmed[nextIndex]
      if !(next >= "a" && next <= "z") { return true }
    }
    return false
  }

  /// An instance of `type`, allocated and initialized in one step.
  ///
  /// **The one way this helper constructs an IMCore object, and it is one call because the
  /// two halves cannot safely be separated.** `+alloc` returns an object at +1 and `-init…`
  /// CONSUMES that +1: it may return the same object, release the receiver and return a
  /// different one, or return nil. Swift knows none of that. An allocation handed to Swift
  /// and initialized in a second call therefore left Swift holding a managed reference to an
  /// object the initializer had already disposed of, and Swift's release of it was a release
  /// of freed memory.
  ///
  /// That is not theoretical: it killed the user's Messages on every
  /// `POST /api/v1/message/attachment`. `CKCompositions.empty` allocated a `CKComposition`,
  /// initialized it through `invoke`, and Messages went down with `EXC_ARM_PAC_FAIL` inside
  /// `swift_unknownObjectRelease` — a PAC failure being what a release of a freed object
  /// looks like on Apple Silicon. Text sends survived the same pattern only because
  /// something else held a reference at the moment it mattered.
  ///
  /// The ownership is settled in `BBAllocateAndInitialize`, in the Objective-C shim, where
  /// ARC can express it; see that function's header for the accounting. Nothing here ever
  /// sees the uninitialized allocation, which is what makes the mistake unavailable rather
  /// than merely documented.
  ///
  /// - Parameters:
  ///   - selector: a designated initializer. `NSNull` in `arguments` means an explicit nil,
  ///     exactly as in `invoke`.
  /// - Throws: when the class cannot allocate, the initializer is missing or mismatched, it
  ///   raises, or it answers nil.
  package static func create(
    _ type: AnyClass,
    _ selector: String,
    _ arguments: [Any] = []
  ) throws -> AnyObject {
    var result: AnyObject?
    var error: NSError?
    let ok = BBAllocateAndInitialize(
      type, NSSelectorFromString(selector), arguments, &result, &error
    )
    guard ok, let result else {
      throw IMCoreLookupError.raised(
        selector: "\(NSStringFromClass(type)) \(selector)",
        reason: error?.localizedDescription ?? "unknown"
      )
    }
    return result
  }

  /// The return encodings `send` can hand back: an object, a class, or void.
  private static let objectReturns: Set<String> = ["@", "#", "v"]

  /// Resolves a selector on an instance to its `Method` and checks its arity, and its return
  /// type when `encodings` is given: the guard every typed door below runs before it calls.
  ///
  /// One function because the call is only safe if every check passed: a selector the
  /// target does not respond to raises an Objective-C exception that takes Messages.app
  /// with it, and a selector with a different argument count reads the wrong registers,
  /// which does not crash; it produces nonsense. `method_getNumberOfArguments` counts the
  /// implicit `self` and `_cmd`, so an explicit argument count is that number minus two.
  /// - Parameter encodings: the return encodings this call site can read, or nil to accept
  ///   any. Checked for the same reason the arity is: a selector whose RETURN has changed
  ///   shape is read through a path built for the old one, and unlike a missing selector
  ///   that does not fail — it produces a plausible, wrong value, or a pointer made out of
  ///   a float.
  private static func resolve(
    _ target: AnyObject,
    _ selectorName: String,
    arity: Int,
    returning encodings: Set<String>? = nil
  ) throws -> (selector: Selector, method: Method) {
    let selector = NSSelectorFromString(selectorName)
    // The METACLASS first, then the class: a class method lives on the metaclass.
    guard target.responds(to: selector),
      let method = class_getInstanceMethod(object_getClass(target), selector)
        ?? class_getInstanceMethod(type(of: target), selector)
    else {
      throw IMCoreLookupError.selectorMissing(
        class: String(describing: type(of: target)), selector: selectorName
      )
    }
    let expected = Int(method_getNumberOfArguments(method)) - 2
    guard expected == arity else {
      throw IMCoreLookupError.argumentCountMismatch(
        selector: selectorName, expected: expected, given: arity
      )
    }
    if let encodings, let encoding = returnEncoding(of: method), !encodings.contains(encoding) {
      throw IMCoreLookupError.nonObjectReturn(selector: selectorName, encoding: encoding)
    }
    return (selector, method)
  }

  /// A method's return encoding, or nil when the runtime has none to give.
  private static func returnEncoding(of method: Method) -> String? {
    guard let raw = method_copyReturnType(method) as UnsafeMutablePointer<CChar>? else {
      return nil
    }
    defer { free(raw) }
    return String(cString: raw)
  }

  /// Refuses a selector any of whose first `count` arguments is not declared as an object.
  ///
  /// The type qualifiers a declaration can carry (`const`, `in`, `out`, `bycopy` and the
  /// rest, `r n N o O R V`) precede the type itself and are skipped. `@` is an object, which
  /// covers a block (`@?`); `#` is a class. An encoding the runtime cannot give is refused,
  /// the safe direction.
  private static func requireObjectArguments(
    _ method: Method, _ selectorName: String, count: Int
  ) throws {
    for index in 0..<count {
      let declared: String
      if let raw = method_copyArgumentType(method, UInt32(index + 2)) {
        declared = String(cString: raw)
        free(raw)
      } else {
        declared = ""
      }
      let type = declared.drop { "rnNoORV".contains($0) }
      guard type.hasPrefix("@") || type.hasPrefix("#") else {
        throw IMCoreLookupError.nonObjectArgument(
          selector: selectorName, index: index, encoding: declared)
      }
    }
  }

  // MARK: - Scalars
  //
  // ONE PATH for every scalar, read or written: `invoke`, which writes each argument by its
  // method's declared type and boxes a scalar return as an `NSNumber` read at its declared
  // width (`BBInvoke` in the shim). No typed IMP cast sits beside it for the zero-argument
  // readers: two paths would give the same question two answers with different checks, and
  // `invoke` is the one that cannot misread a register.
  //
  // What a door below adds over a bare `invoke` is the RETURN check, before the call, when the
  // runtime can describe the method: an integer read of a `double`, or a BOOL read of an
  // object that happens to be an `NSNumber`, is refused rather than converted.

  /// Integer widths, signed and unsigned, plus `BOOL`/`char`.
  private static let integerReturns: Set<String> = [
    "c", "C", "s", "S", "i", "I", "l", "L", "q", "Q", "B",
  ]
  /// `BOOL` is `B` on arm64 and `c` historically; both box to a number whose `boolValue` is
  /// the answer.
  private static let boolReturns: Set<String> = ["B", "c", "C"]
  private static let scalarReturns: Set<String> = integerReturns.union(["f", "d"])

  /// The one scalar door: checks what can be checked, then calls through `invoke`.
  ///
  /// A target the runtime cannot describe (a proxy that forwards the selector) is not
  /// refused here: `BBInvoke` asks the object for its method signature, which is the answer a
  /// forwarding proxy gives, and checks the arity against it.
  private static func scalar(
    _ target: AnyObject,
    _ selectorName: String,
    _ arguments: [Any],
    returning encodings: Set<String>,
    expected: String
  ) throws -> NSNumber {
    let selector = NSSelectorFromString(selectorName)
    guard target.responds(to: selector) else {
      throw IMCoreLookupError.selectorMissing(
        class: String(describing: type(of: target)), selector: selectorName)
    }
    let describable =
      class_getInstanceMethod(object_getClass(target), selector)
      ?? class_getInstanceMethod(type(of: target), selector)
    if describable != nil {
      _ = try resolve(target, selectorName, arity: arguments.count, returning: encodings)
    }
    guard let number = try invoke(target, selectorName, arguments) as? NSNumber else {
      throw IMCoreLookupError.unexpectedReturn(selector: selectorName, expected: expected)
    }
    return number
  }

  /// A selector taking a single BOOL argument, for its effect.
  ///
  /// `perform` would box the argument as an object, so the callee would read the NSNumber's
  /// POINTER as the byte, and every non-null pointer is non-zero, so `false` would arrive as
  /// `true`. Setting a typing indicator that can only ever turn on is exactly the kind of
  /// bug that looks like Messages misbehaving. Through `invoke`, the value is written at the
  /// parameter's declared width.
  package static func callBool(
    _ target: AnyObject,
    _ selectorName: String,
    _ value: Bool
  ) throws {
    let (_, method) = try resolve(target, selectorName, arity: 1)
    let declared: String
    if let raw = method_copyArgumentType(method, 2) {
      declared = String(cString: raw)
      free(raw)
    } else {
      declared = ""
    }
    guard boolReturns.contains(declared) else {
      throw IMCoreLookupError.nonObjectArgument(
        selector: selectorName, index: 0, encoding: declared)
    }
    try invoke(target, selectorName, [NSNumber(value: value)])
  }

  /// An integer return, with or without arguments.
  package static func integer(
    _ target: AnyObject, _ selectorName: String, _ arguments: [Any] = []
  ) throws -> Int {
    try scalar(
      target, selectorName, arguments, returning: integerReturns, expected: "an integer"
    ).intValue
  }

  /// A `double` return.
  ///
  /// FindMy is why this exists: `FMLLocation` reports latitude, longitude, altitude,
  /// accuracy and its timestamp as bare `double`s. Through `perform` each of those bit
  /// patterns would be read as an object pointer: a latitude of 37.33 becomes an address
  /// in the low four billion, and the first message sent to it segfaults **Messages**.
  /// Only `d` is accepted: a selector that returns `float` on some future release would
  /// otherwise produce a plausible, wrong coordinate.
  package static func double(
    _ target: AnyObject, _ selectorName: String, _ arguments: [Any] = []
  ) throws -> Double {
    try scalar(target, selectorName, arguments, returning: ["d"], expected: "a double")
      .doubleValue
  }

  /// A BOOL return, with or without arguments.
  ///
  /// Never through `perform`: a BOOL return is a single byte, not an object, so `NO` would
  /// read as nil and `YES` as an address that is not an object, which crashes on the next
  /// message sent to it.
  package static func bool(
    _ target: AnyObject, _ selectorName: String, _ arguments: [Any] = []
  ) throws -> Bool {
    try scalar(target, selectorName, arguments, returning: boolReturns, expected: "a BOOL")
      .boolValue
  }

  /// A BOOL return from a selector taking ONE object argument, which may be nil.
  /// `IMFMFSession`'s relationship checks (`handleIsSharingLocationWithMe:` and its
  /// siblings) are all this shape.
  package static func bool(
    _ target: AnyObject,
    _ selectorName: String,
    with argument: AnyObject?
  ) throws -> Bool {
    try bool(target, selectorName, [argument ?? NSNull()])
  }

  /// Any scalar return, boxed: for a call site that reads it more than one way.
  ///
  /// A method that returns `void`, a struct or a pointer is refused, as a lookup error
  /// rather than as a value, because asking for a number from a selector that has none to
  /// give is a mistake in the call site, not a state of the system.
  package static func number(
    _ target: AnyObject,
    _ selectorName: String,
    _ arguments: [Any] = []
  ) throws -> NSNumber {
    try scalar(
      target, selectorName, arguments, returning: scalarReturns,
      expected: "a scalar return value")
  }

  // MARK: - Typed reads

  package static func string(_ target: AnyObject, _ selectorName: String) throws -> String? {
    try send(target, selectorName) as? String
  }

  package static func objects(_ target: AnyObject, _ selectorName: String) throws -> [AnyObject] {
    (try send(target, selectorName) as? [AnyObject]) ?? []
  }

  /// The names IMCore gives a singleton accessor, tried in this order.
  package static let singletonAccessors = [
    "sharedInstance", "sharedController", "sharedRegistry", "defaultInstance",
  ]

  /// The `sharedInstance`-style singleton of a class, under whichever name it uses.
  ///
  /// IMCore is not consistent about this (`sharedInstance`, `sharedController`,
  /// `sharedRegistry` and `defaultInstance` all appear), so the accessor is discovered
  /// rather than assumed, which also absorbs a rename between releases.
  package static func sharedInstance(
    ofClass name: String,
    accessors: [String] = singletonAccessors
  ) throws -> AnyObject {
    let type: AnyClass = try requireClass(name)
    for accessor in accessors {
      // Through `send`, so the probe gets the arity check, the return-type check and the
      // exception barrier. It tries four accessor names against a class it has just looked
      // up, so it is precisely the call most likely to meet a selector that exists and
      // answers something other than an object: the `EXC_ARM_PAC_FAIL` described in `send`.
      //
      // A raised exception is a MISS rather than a failure: these are alternative spellings
      // and the loop is meant to try the next one.
      guard responds(type as AnyObject, to: accessor) else { continue }
      if let instance = try? send(type as AnyObject, accessor) {
        return instance
      }
    }
    throw IMCoreLookupError.selectorMissing(
      class: name, selector: accessors.joined(separator: " / ")
    )
  }
}

extension IMCoreRuntime {

  /// **Callers must already be on the main thread.**
  ///
  /// IMCore requires it and enforces it with `dispatch_assert_queue()`, which raises
  /// `EXC_BREAKPOINT`: `__builtin_trap`, not an `NSException`. Nothing can catch it and
  /// the process dies; measured, with `_dispatch_assert_queue_fail` at the top of a
  /// Messages crash report.
  ///
  /// That guarantee is provided STRUCTURALLY rather than defensively: `IMCoreBridge` is
  /// `@MainActor` and `HelperDispatch.perform` is too, so the hop happens once per request
  /// at the boundary and the compiler checks it. Forcing the hop here with
  /// `DispatchQueue.main.sync` on every call also works, but blocks a helper thread each
  /// time and cannot run under `swift test` at all; a test host does not drain the main
  /// queue, so the suite deadlocks. Keeping the isolation on the type avoids both, and the
  /// test-only escape hatch the second would otherwise need.
  ///
  /// Nothing here dispatches. These functions run wherever their caller is, which in
  /// production is the main actor and in tests is the test thread, safe there, because
  /// Foundation objects assert no queue.

  /// Invokes a selector with any number of object arguments, inside the exception barrier.
  ///
  /// This is the general path, and it is what the send methods need: IMCore's message
  /// constructor takes ELEVEN arguments, which neither `perform` (two) nor the typed casts
  /// above (four) can reach. It is also the safest path, because every call goes through
  /// `@try/@catch`: Swift cannot catch an Objective-C `@throw`, and an uncaught one calls
  /// `abort()` in the host process.
  ///
  /// `NSNull` in `arguments` means an explicit nil, since an array cannot hold one.
  @discardableResult
  package static func invoke(
    _ target: AnyObject,
    _ selectorName: String,
    _ arguments: [Any] = []
  ) throws -> AnyObject? {
    let selector = NSSelectorFromString(selectorName)
    var result: AnyObject?
    var error: NSError?

    let ok = BBInvoke(target, selector, arguments, &result, &error)
    guard ok else {
      throw IMCoreLookupError.raised(
        selector: selectorName,
        reason: error?.localizedDescription ?? "unknown"
      )
    }
    return result
  }

  /// Invokes a selector one of whose parameters is an `id *` out-parameter, and answers both
  /// the method's own return value and the object it wrote through that parameter.
  ///
  /// `arguments` are the OTHER arguments, in order; the out-parameter is inserted at
  /// `outIndex` (its position among all of the selector's arguments). The shim refuses a
  /// selector whose parameter there is not declared `^@`, so a wrong index is an error, not a
  /// write through a fabricated address. See `BBOutObject`.
  package static func invoke(
    _ target: AnyObject,
    _ selectorName: String,
    _ arguments: [Any] = [],
    receivingObjectAt outIndex: Int
  ) throws -> (result: AnyObject?, received: AnyObject?) {
    let box = BBOutObject()
    var all = arguments
    all.insert(box, at: min(max(outIndex, 0), all.count))
    let result = try invoke(target, selectorName, all)
    return (result, box.value as AnyObject?)
  }

  /// Runs a block inside the exception barrier.
  ///
  /// **Every dispatch in this file runs inside a barrier**, reads and writes alike: `send`'s
  /// `perform` runs inside this one, and `invoke` (which every scalar door goes through) and
  /// `create` inside the same `@try/@catch` in the shim (`BBInvoke`,
  /// `BBAllocateAndInitialize`). So a raise from IMCore is an error the caller
  /// can report, never an `abort()` inside the user's Messages, whichever door the call came
  /// through. `IMCoreRuntimeBarrierPolicyTests` fails the build on a dispatch here outside
  /// one. Beyond this file it is for a C function looked up by name
  /// (`IMCreateThreadIdentifierForMessagePartChatItem`), which no door here can reach.
  package static func guarding<T>(_ selectorName: String, _ body: () -> T) throws -> T {
    var value: T?
    var error: NSError?
    let ok = BBCatchingExceptions({ value = body() }, &error)
    guard ok, let value else {
      throw IMCoreLookupError.raised(
        selector: selectorName,
        reason: error?.localizedDescription ?? "unknown"
      )
    }
    return value
  }
}

// MARK: - Optional reads
//
// THE DOOR FOR A READ WHOSE FAILURE IS A DEFAULT, NOT AN ERROR. Most of what the helper reads
// is a property that fills one field of a reply: a chat's filter flags, an account's login, a
// FindMy session's sharing switches. When one cannot be read the field falls back (`false`,
// nil, an empty list) and the rest of the reply is still worth sending, so the typed getters
// above were called as `try?`. That folded two different answers into one nil: "the property
// is nil" and "this macOS has no such selector". A getter renamed in a later release then
// produced plausible wrong data with nothing logged and nothing reported.
//
// These keep the fallback and split the answers. A value, including a genuine nil, comes
// back. A failure that says the API is not there in the shape this helper was written
// against (`IMCoreLookupError.isAbsentFromThisOS`) is RECORDED in `missingSelectors`, once per
// class and selector, and the read answers nil. The record rides the registration `ping` and
// every `heartbeat` reply to the server, which logs each one once and shows the list beside
// the Private API status. An exception IMCore raised, or a value of the wrong kind, is a
// refusal from an API that is there: it answers nil and is not recorded, because it is no
// evidence about the release.
//
// RECORDED, NOT THROWN. A throw would be safe for the process (it is a Swift error, inside
// the barrier) but would turn one missing field into a failed request: `FindMyStatus` would
// stop answering because one of its six flags moved, which is a worse outcome for the client
// than the default it gets today. Recording keeps what the caller relied on and puts the miss
// where someone can see it. A read is cheap on the path that matters: nothing is locked
// unless the read failed.
//
// A read whose absence is a legitimate ANSWER says so. `absence: .expected` is a rung of a
// version ladder whose newer rung is read unexcused, or an accessor asked of an object that
// may be one of several classes. `absence: .expectedBefore(macOS: 26)` is a getter that
// ARRIVED in that release, read on every release: excused below it, recorded from it on, so
// the day it moves again is still seen. Either excuses only a missing NAME; a selector that
// is there with a different shape is recorded wherever it is asked.
//
// `CodePatternPolicyTests` counts the `try? IMCoreRuntime` lines left in `Helper/`, and that
// count may only fall.

extension IMCoreRuntime {

  /// The major macOS release this process runs on, which every release-dependent answer
  /// about a missing name is measured against: `Absence.expectedBefore(macOS:)` here, and the
  /// release ranges `IMCoreSelectorTests` pins each selector to.
  package static var runningMajorVersion: Int {
    ProcessInfo.processInfo.operatingSystemVersion.majorVersion
  }

  /// Whether a read's class or selector may legitimately be absent.
  package enum Absence: Sendable, Equatable {
    /// It is present on every supported release, so its absence is recorded.
    case unexpected
    /// The target may not have it, and that is the answer: a ladder rung whose newer rung is
    /// read unexcused, or an object that may be one of several classes.
    case expected
    /// It arrived in this major release: absent below it is the answer, absent from it on
    /// is recorded.
    case expectedBefore(macOS: Int)

    /// Whether a missing name is an answer on the macOS this process runs on.
    var excusesMissingName: Bool {
      switch self {
      case .unexpected: false
      case .expected: true
      case .expectedBefore(let major):
        IMCoreRuntime.runningMajorVersion < major
      }
    }
  }

  /// Every read, since this process started, that met a class or selector this macOS lacks.
  package static let missingSelectors = MissingSelectorLog()

  /// An object return, or nil. `send`'s checks, and its zero to two object arguments.
  package static func readObject(
    _ target: AnyObject,
    _ selectorName: String,
    _ arguments: Any?...,
    absence: Absence = .unexpected
  ) -> AnyObject? {
    reading(target, selectorName, absence) {
      try send(target, selectorName, arguments: arguments)
    }
  }

  /// A string return, or nil, including when the object answered is not a string.
  package static func readString(
    _ target: AnyObject, _ selectorName: String, absence: Absence = .unexpected
  ) -> String? {
    reading(target, selectorName, absence) { try string(target, selectorName) }
  }

  /// An array return, or empty: what `objects` answers, with a miss recorded.
  package static func readObjects(
    _ target: AnyObject, _ selectorName: String, absence: Absence = .unexpected
  ) -> [AnyObject] {
    reading(target, selectorName, absence) { try objects(target, selectorName) } ?? []
  }

  /// A BOOL return, or nil. Through `bool`, so the byte is never read as a pointer.
  package static func readBool(
    _ target: AnyObject, _ selectorName: String, _ arguments: [Any] = [],
    absence: Absence = .unexpected
  ) -> Bool? {
    reading(target, selectorName, absence) { try bool(target, selectorName, arguments) }
  }

  /// A BOOL return from a selector taking one object argument, which may be nil.
  package static func readBool(
    _ target: AnyObject, _ selectorName: String, with argument: AnyObject?,
    absence: Absence = .unexpected
  ) -> Bool? {
    reading(target, selectorName, absence) {
      try bool(target, selectorName, with: argument)
    }
  }

  /// An integer return, or nil.
  package static func readInteger(
    _ target: AnyObject, _ selectorName: String, absence: Absence = .unexpected
  ) -> Int? {
    reading(target, selectorName, absence) { try integer(target, selectorName) }
  }

  /// A `double` return, or nil.
  package static func readDouble(
    _ target: AnyObject, _ selectorName: String, absence: Absence = .unexpected
  ) -> Double? {
    reading(target, selectorName, absence) { try double(target, selectorName) }
  }

  /// A class's singleton, or nil. A class that is absent is recorded with no selector, and
  /// one that answers none of `accessors` is recorded under all of them.
  ///
  /// An accessor that is THERE and answers nil is not a miss: a singleton can be absent in
  /// a configuration (FindMy switched off by policy) on a release that has every name.
  package static func readSharedInstance(
    ofClass name: String,
    accessors: [String] = singletonAccessors,
    absence: Absence = .unexpected
  ) -> AnyObject? {
    guard let type = lookUpClass(name) else {
      if !absence.excusesMissingName {
        missingSelectors.record(HelperMissingSelector(className: name, selector: nil))
      }
      return nil
    }
    guard firstResponding(type as AnyObject, among: accessors) != nil else {
      if !absence.excusesMissingName {
        missingSelectors.record(
          HelperMissingSelector(className: name, selector: accessors.joined(separator: " / ")))
      }
      return nil
    }
    do {
      return try sharedInstance(ofClass: name, accessors: accessors)
    } catch {
      // Every accessor answered nil or raised: a singleton this configuration does not
      // have, which is an answer about the Mac rather than about the release.
      return nil
    }
  }

  /// The one body every optional read runs: the value, or nil with the miss recorded.
  private static func reading<Value>(
    _ target: AnyObject,
    _ selectorName: String,
    _ absence: Absence,
    _ body: () throws -> Value?
  ) -> Value? {
    do {
      return try body()
    } catch let error as IMCoreLookupError {
      if error.isAbsentFromThisOS, !(error.isNameMissing && absence.excusesMissingName) {
        missingSelectors.record(
          HelperMissingSelector(className: ownerName(of: target), selector: selectorName))
      }
      return nil
    } catch {
      return nil
    }
  }

  /// The class a read was asked of, by its runtime name: an instance's class, or for a class
  /// object asked about a class method, the class itself (its metaclass shares the name).
  static func ownerName(of target: AnyObject) -> String {
    object_getClass(target).map { String(cString: class_getName($0)) } ?? "object"
  }
}

/// The reads that met a class or selector this macOS lacks, once each.
///
/// Thread-safe, because a read runs wherever its caller does: the main actor in production,
/// the test thread under `swift test`. Bounded, so a selector name built at run time cannot
/// grow it without limit inside the user's Messages; past `limit`, a new entry is dropped,
/// and what is already recorded is already enough to say a release moved.
package final class MissingSelectorLog: Sendable {

  package static let limit = 256

  private let entries = OSAllocatedUnfairLock<Set<HelperMissingSelector>>(initialState: [])

  package init() {}

  /// Records `entry`, and answers whether it was new.
  @discardableResult
  package func record(_ entry: HelperMissingSelector) -> Bool {
    entries.withLock { recorded in
      guard recorded.count < Self.limit else { return false }
      return recorded.insert(entry).inserted
    }
  }

  /// Everything recorded so far, in the registration's and the heartbeat's form.
  package var report: HelperMissingSelectorReport {
    HelperMissingSelectorReport(selectors: Array(entries.withLock { $0 }))
  }

  /// What both helpers answer a `heartbeat` with.
  package var heartbeat: HelperHeartbeat {
    HelperHeartbeat(missingSelectors: report)
  }
}
