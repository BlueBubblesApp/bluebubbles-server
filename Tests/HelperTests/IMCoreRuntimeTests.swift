//  IMCoreRuntimeTests
//
//  The IMCore call sites cannot be tested here: they need Messages.app running with the
//  helper injected, which needs SIP disabled. The dispatch machinery underneath them can be,
//  against ordinary Foundation classes, and that is where the dangerous mistakes live:
//
//    - Sending an unrecognized selector raises an ObjC exception, and an uncaught one inside
//      Messages.app terminates **Messages**. The user loses their app because we probed for
//      a method that moved.
//    - Reading a BOOL through `perform` interprets one byte as a pointer. `NO` reads as nil
//      and `YES` reads as an address that is not an object.
//    - `perform` returns an unmanaged reference; without retaining it the result is released
//      before the caller reads it, which usually survives long enough to look correct.
//
//  Every one of those is a crash in someone else's process, so each is pinned below.

import BBPrivateAPIContract
import BlueBubblesHelper
import Foundation
import HelperShared
import Testing

@Suite("IMCoreRuntime")
struct IMCoreRuntimeTests {

  // MARK: - Class lookup

  @Test("a present class resolves")
  func classLookup() throws {
    #expect(IMCoreRuntime.lookUpClass("NSString") != nil)
    #expect(IMCoreRuntime.lookUpClass("NSMutableArray") != nil)
    _ = try IMCoreRuntime.requireClass("NSObject")
  }

  /// The behavior that keeps a moved IMCore class from being a crash: a clear error
  /// naming what is missing.
  @Test("an absent class is a named error, not a crash")
  func absentClass() {
    #expect(IMCoreRuntime.lookUpClass("IMDefinitelyNotARealClass") == nil)
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.requireClass("IMDefinitelyNotARealClass")
    }
  }

  @Test("class lookup is cached and stable")
  func caching() {
    let first: AnyClass? = IMCoreRuntime.lookUpClass("NSDate")
    let second: AnyClass? = IMCoreRuntime.lookUpClass("NSDate")
    let sameClass = first === second
    #expect(sameClass)
    // A negative result caches too, so a missing class is not re-walked on every call.
    #expect(IMCoreRuntime.lookUpClass("IMStillNotReal") == nil)
    #expect(IMCoreRuntime.lookUpClass("IMStillNotReal") == nil)
  }

  // MARK: - Sending

  @Test("a zero-argument selector returns its value")
  func zeroArguments() throws {
    let string = "hello" as NSString
    #expect(try IMCoreRuntime.send(string, "uppercaseString") as? String == "HELLO")
    #expect(try IMCoreRuntime.string(string, "lowercaseString") == "hello")
  }

  @Test("one and two argument selectors dispatch")
  func withArguments() throws {
    let array = NSMutableArray()
    try IMCoreRuntime.send(array, "addObject:", "first")
    #expect(array.count == 1)

    let dictionary = NSMutableDictionary()
    try IMCoreRuntime.send(dictionary, "setObject:forKey:", "value", "key")
    #expect(dictionary["key"] as? String == "value")
  }

  /// The one that would terminate Messages. It must be an error, every time.
  @Test("an unrecognized selector is an error rather than an exception")
  func unrecognizedSelector() {
    let object = NSObject()
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.send(object, "thisSelectorDoesNotExist")
    }
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.send(object, "alsoNotReal:", "argument")
    }
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.invoke(object, "notReal:::", [NSNull(), NSNull(), NSNull()])
    }
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.bool(object, "notABoolGetter")
    }
  }

  /// `perform` handles at most two object arguments. Silently dropping a third would call
  /// the method with whatever happened to be in that register.
  @Test("more than two arguments is refused, not truncated")
  func tooManyArguments() {
    let array = NSMutableArray()
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.send(array, "addObject:", "a", "b", "c")
    }
  }

  @Test("responds reports accurately")
  func responds() {
    let string = "x" as NSString
    #expect(IMCoreRuntime.responds(string, to: "uppercaseString"))
    #expect(!IMCoreRuntime.responds(string, to: "nopeNotHere"))
    #expect(IMCoreRuntime.instancesRespond(NSString.self, to: "uppercaseString"))
    #expect(!IMCoreRuntime.instancesRespond(NSString.self, to: "nopeNotHere"))
  }

  // MARK: - Version ladders

  @Test("a ladder takes the first rung the target answers, newest first")
  func ladderPicksTheFirstAnsweringRung() throws {
    let string = "x" as NSString
    #expect(
      try IMCoreRuntime.requireResponding(
        string, among: ["nopeNotHere", "uppercaseString", "lowercaseString"])
        == "uppercaseString")
    let rung = try IMCoreRuntime.requireResponding(
      string, among: [("nopeNotHere", 1), ("lowercaseString", 2)])
    #expect(rung.selector == "lowercaseString" && rung.value == 2)
    #expect(IMCoreRuntime.firstResponding(string, among: ["nopeNotHere"]) == nil)
  }

  /// The one answer for an exhausted ladder: `selectorMissing`, naming every rung, which
  /// both helper boundaries report as `unavailableOnThisOS`. Hand-written ladders had said
  /// `rejectedByMessages` for this, which reads as "try again" to somebody whose macOS will
  /// never have the selector.
  @Test("an exhausted ladder is a lookup error naming every rung")
  func exhaustedLadderIsUnavailable() {
    let string = "x" as NSString
    do {
      try IMCoreRuntime.requireResponding(string, among: ["nopeOne", "nopeTwo"])
      Issue.record("an exhausted ladder answered")
    } catch let error as IMCoreLookupError {
      guard case .selectorMissing(_, let selectors) = error else {
        Issue.record("expected selectorMissing, got \(error)")
        return
      }
      #expect(selectors == "nopeOne / nopeTwo")
      guard case .unavailableOnThisOS(let method, _) = error.privateAPIError(method: "leaveChat")
      else {
        Issue.record("a lookup error must translate to unavailableOnThisOS")
        return
      }
      #expect(method == "leaveChat")
    } catch {
      Issue.record("unexpected \(error)")
    }

    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.requireInstancesResponding(NSString.self, among: [("nopeInit", 0)])
    }
  }

  // MARK: - Typed reads

  /// A BOOL return is one byte. Read through `perform` it becomes a pointer: `NO` reads as
  /// nil, `YES` reads as an address that is not an object and crashes on first use.
  @Test("BOOL returns read correctly in both states")
  func boolReturns() throws {
    let empty = NSArray()
    let populated = NSArray(array: ["x"])

    // `containsObject:` is not a zero-argument getter, so use ones that are.
    #expect(try IMCoreRuntime.bool("" as NSString, "boolValue") == false)
    #expect(try IMCoreRuntime.bool("1" as NSString, "boolValue") == true)
    #expect(try IMCoreRuntime.bool("YES" as NSString, "boolValue") == true)

    // And that a false result is genuinely false rather than a nil that read as false.
    #expect(try IMCoreRuntime.bool("0" as NSString, "boolValue") == false)
    _ = empty
    _ = populated
  }

  @Test("object array returns decode")
  func objectArrays() throws {
    let dictionary = NSDictionary(dictionary: ["a": 1, "b": 2])
    let keys = try IMCoreRuntime.objects(dictionary, "allKeys")
    #expect(keys.count == 2)

  }

  /// The third crash, and the one arity checking does not catch.
  ///
  /// `perform` hands back whatever the method returned as though it were an object
  /// pointer. `count` returns `NSUInteger`, so an array of 2 becomes address 0x2 and the
  /// first message sent to it segfaults. The selector exists and takes no arguments:
  /// only its RETURN type makes it unsafe on this path.
  @Test("a non-object return is refused rather than read as a pointer")
  func nonObjectReturn() {
    let array = NSArray(array: ["a", "b"])
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.send(array, "count")
    }
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.objects(array, "count")
    }
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.string(array, "count")
    }
  }

  @Test("integer returns read through a typed accessor")
  func integerReturns() throws {
    #expect(try IMCoreRuntime.integer(NSArray(array: ["a", "b", "c"]), "count") == 3)
    #expect(try IMCoreRuntime.integer(NSArray(), "count") == 0)
    #expect(try IMCoreRuntime.integer("42" as NSString, "integerValue") == 42)
  }

  /// The crash this whole file exists to prevent, and the one my first version missed.
  ///
  /// `responds(to:)` answers "does this selector exist", NOT "does it take the arguments I
  /// am about to pass". `sortedArrayUsingSelector:` exists on NSArray, so the check passed,
  /// and calling it with no arguments passed whatever was in that register as a `SEL`,
  /// which aborted the process. Inside Messages.app that terminates the user's Messages.
  @Test("argument count is checked against the method, not just its existence")
  func arityIsChecked() {
    let array = NSArray(array: ["a", "b"])

    // Exists, but takes one argument.
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.objects(array, "sortedArrayUsingSelector:")
    }
    // Exists, but takes none.
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.send(array, "count", "unexpected")
    }
    // A BOOL getter must be zero-argument too.
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.bool(array, "containsObject:")
    }
    // And `invoke`, the door for anything with more than two arguments.
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.invoke(NSMutableArray(), "addObject:", [NSNull(), NSNull(), NSNull()])
    }
  }

  @Test("the arity error names both counts")
  func arityMessage() {
    let error = IMCoreLookupError.argumentCountMismatch(
      selector: "sendMessage:onChat:", expected: 2, given: 1
    )
    #expect(error.description.contains("sendMessage:onChat:"))
    #expect(error.description.contains("2"))
  }

  /// The returned object must outlive the call. Without an explicit retain the value is
  /// released before the caller reads it, which usually survives long enough to look like
  /// it worked, and then does not.
  @Test("a returned object survives the call")
  func returnedObjectLifetime() throws {
    var results: [String] = []
    for index in 0..<200 {
      let source = NSString(string: "value-\(index)")
      if let upper = try IMCoreRuntime.send(source, "uppercaseString") as? String {
        results.append(upper)
      }
    }
    #expect(results.count == 200)
    #expect(results[42] == "VALUE-42")
    #expect(results.last == "VALUE-199")
  }

  // MARK: - Singletons

  /// IMCore is inconsistent about the accessor name: `sharedInstance`,
  /// `sharedController`, `sharedRegistry` and `defaultInstance` all appear, so it is
  /// discovered rather than assumed, which also absorbs a rename between releases.
  @Test("a singleton is found under any of its accessor names")
  func singletonDiscovery() throws {
    // NSFileManager exposes `defaultManager`, which is deliberately NOT in the default
    // list, so the default lookup fails and an explicit one succeeds. That is exactly
    // the shape of an IMCore rename.
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.sharedInstance(ofClass: "NSFileManager")
    }
    let manager = try IMCoreRuntime.sharedInstance(
      ofClass: "NSFileManager", accessors: ["defaultManager"]
    )
    #expect(manager is FileManager)
  }

  @Test("a singleton on a missing class is a named error")
  func singletonOnMissingClass() {
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.sharedInstance(ofClass: "IMNotARealClass")
    }
  }

  /// Every error says which class and which selector. A helper that fails inside another
  /// process leaves nothing but this message to debug from.
  @Test("errors name what was missing")
  func errorMessages() {
    let missingClass = IMCoreLookupError.classMissing("IMChatRegistry")
    #expect(missingClass.description.contains("IMChatRegistry"))

    let missingSelector = IMCoreLookupError.selectorMissing(
      class: "IMChat", selector: "sendMessage:"
    )
    #expect(missingSelector.description.contains("IMChat"))
    #expect(missingSelector.description.contains("sendMessage:"))
  }
}

@Suite("Objective-C exception barrier")
struct ExceptionBarrierTests {

  /// The property everything else rests on.
  ///
  /// Swift's `do/catch` does not catch an Objective-C `@throw`, and an uncaught NSException
  /// calls `abort()`. Inside Messages.app that is the user losing their app because we
  /// probed something. Every test below would terminate this process without the barrier:
  /// which is exactly why they are worth running.
  @Test("a raising call becomes an error instead of an abort")
  func raisesBecomeErrors() {
    // A nil key raises NSInvalidArgumentException. Both parameters are objects, so this
    // passes the argument-type guard and genuinely reaches the callee, which is what
    // makes it a test of the barrier rather than of the guard.
    let dictionary = NSMutableDictionary()
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.invoke(dictionary, "setObject:forKey:", ["value", NSNull()])
    }
  }

  @Test("the error carries the exception's name and reason")
  func errorDetail() {
    do {
      _ = try IMCoreRuntime.invoke(
        NSMutableDictionary(), "setObject:forKey:", ["value", NSNull()]
      )
      Issue.record("expected a raise")
    } catch let error as IMCoreLookupError {
      let text = error.description
      #expect(text.contains("setObject:forKey:"))
      // The reason string is the only diagnostic that survives: the stack is gone by
      // the time the barrier returns.
      #expect(text.contains("Exception") || text.contains("nil"))
    } catch {
      Issue.record("unexpected error type: \(error)")
    }
  }

  @Test("a successful call returns its value")
  func successfulInvoke() throws {
    let joined = try IMCoreRuntime.invoke(
      "hello " as NSString, "stringByAppendingString:", ["world"]
    )
    #expect(joined as? String == "hello world")
  }

  @Test("a void method returns nil rather than garbage")
  func voidReturn() throws {
    let mutable = NSMutableArray()
    let result = try IMCoreRuntime.invoke(mutable, "addObject:", ["x"])
    #expect(result == nil)
    #expect(mutable.count == 1)
  }

  /// The reason `invoke` exists at all: IMCore's message constructor takes ELEVEN
  /// arguments, and `perform` reaches two.
  @Test("more than two arguments work")
  func manyArguments() throws {
    let replaced = try IMCoreRuntime.invoke(
      "hello world" as NSString,
      "stringByReplacingOccurrencesOfString:withString:", ["world", "there"]
    )
    #expect(replaced as? String == "hello there")

    // Six object arguments, which is past everything `perform` and the typed casts can
    // reach and into the territory IMCore's constructors occupy.
    let target = ManyArgumentTarget()
    let result = try IMCoreRuntime.invoke(
      target, "a:b:c:d:e:f:", ["1", "2", "3", "4", "5", "6"]
    )
    #expect(result as? String == "1-2-3-4-5-6")
    #expect(target.received == 6)
  }

  @Test("a wrong argument count is refused")
  func arityRefused() {
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.invoke(NSMutableArray(), "addObject:", ["a", "b"])
    }
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.invoke(NSMutableArray(), "addObject:", [])
    }
  }

  @Test("an unrecognized selector is refused before it can raise")
  func unrecognized() {
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.invoke(NSObject(), "definitelyNotAMethod")
    }
  }

  /// `NSNull` is how a caller spells an explicit nil, since an array cannot hold one.
  /// IMCore's constructors take nil for most of their eleven arguments.
  @Test("NSNull passes a real nil")
  func explicitNil() throws {
    let dictionary = NSMutableDictionary()
    dictionary["key"] = "value"
    // `setValue:forKey:` with nil REMOVES the key, which is what proves nil arrived as
    // a real nil rather than as an NSNull object.
    _ = try IMCoreRuntime.invoke(dictionary, "setValue:forKey:", [NSNull(), "key"])
    #expect(dictionary["key"] == nil)
  }

  // MARK: - Scalar returns
  //
  // A scalar return must not be DROPPED. Reading the return value only when the encoding
  // is an object brings `-deleteAllHistory` (BOOL) and `-markAsSpam:` (a count) back nil,
  // which is what a void method returns: the caller then cannot tell a call that did
  // nothing from a call with nothing to say.

  @Test("a scalar return comes back boxed at its declared width")
  func scalarReturns() throws {
    let target = ScalarReturnTarget()

    // BOOL in both states. `false` is the dangerous one: dropped, it was nil, and nil is
    // exactly what a successful void call looks like.
    #expect(try IMCoreRuntime.bool(target, "returnsTrue") == true)
    #expect(try IMCoreRuntime.bool(target, "returnsFalse") == false)

    // Read at the declared width. A `char` return read into a wider local would carry
    // whatever was in the adjacent bytes, and -1 would not survive the trip.
    #expect(try IMCoreRuntime.number(target, "returnsChar").int8Value == -1)
    #expect(try IMCoreRuntime.integer(target, "returnsInt") == 1_000_000)
    #expect(
      try IMCoreRuntime.number(target, "returnsUnsignedLongLong").uint64Value
        == 18_000_000_000_000_000_000
    )
    #expect(try IMCoreRuntime.number(target, "returnsDouble").doubleValue == 2.5)

    // With an argument, which is the case the typed-IMP accessors cannot reach at all.
    #expect(try IMCoreRuntime.integer(target, "doubled:", [21]) == 42)
  }

  @Test("a void return is still nil, and asking it for a number is an error")
  func voidHasNoNumber() throws {
    let mutable = NSMutableArray()
    #expect(try IMCoreRuntime.invoke(mutable, "addObject:", ["x"]) == nil)
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.number(NSMutableArray(), "addObject:", ["x"])
    }
  }

  /// Boxing must not change what an object-returning selector answers, since every existing
  /// call site reads one.
  @Test("object returns are unaffected")
  func objectReturnsUnchanged() throws {
    #expect(
      try IMCoreRuntime.invoke("a" as NSString, "stringByAppendingString:", ["b"])
        as? String == "ab"
    )
  }

  // MARK: - Object out-parameters
  //
  // Some framework methods hand back a second object through an `id *`. The shim accepts
  // only nil for any other pointer; an out-object box is the one thing it writes through,
  // and only into a parameter declared `^@`.

  @Test("an id * parameter delivers its object, beside the return value")
  func receivesOutObject() throws {
    let target = OutParameterTarget()
    let (result, received) = try IMCoreRuntime.invoke(
      target, "joined:extra:", ["a"], receivingObjectAt: 1)
    #expect(result as? String == "a!")
    #expect(received as? [String] == ["a", "a"])
  }

  @Test("an id * the callee leaves alone comes back nil")
  func outObjectUnwritten() throws {
    let target = OutParameterTarget()
    let (result, received) = try IMCoreRuntime.invoke(
      target, "untouched:", [], receivingObjectAt: 0)
    #expect(result as? Bool == true)
    #expect(received == nil)
  }

  /// Foundation's own `NSError **`, which encodes the same way: a real callee writing an
  /// autoreleased object, rather than one written in this file.
  @Test("Foundation's NSError ** arrives through the same door")
  func receivesFoundationError() throws {
    let (result, received) = try IMCoreRuntime.invoke(
      FileManager.default, "attributesOfItemAtPath:error:",
      ["/definitely/not/a/real/path"], receivingObjectAt: 1)
    #expect(result == nil)
    #expect(received is NSError)
  }

  /// A box in an OBJECT slot would arrive as the box itself, which the callee would take for
  /// its argument. Refused by the declared type, not by what the caller meant.
  @Test("a box is refused anywhere but an id * parameter")
  func outObjectWrongSlot() {
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.invoke(
        "a" as NSString, "stringByAppendingString:", [], receivingObjectAt: 0)
    }
  }

  @Test("guarding catches a raise from a typed call")
  func guarding() {
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.guarding("objectAtIndex:") {
        // Provokes the same NSRangeException from inside a plain Swift closure.
        (NSArray(array: ["x"]) as NSArray).object(at: 99)
      }
    }
    let count = try? IMCoreRuntime.guarding("count") { NSArray(array: ["x"]).count }
    #expect(count == 1)
  }
}

/// Scalar returns of every width the boxing path handles.
///
/// Foundation has plenty of these (`-count`, `-boolValue`) but not with arguments and not
/// in every width, and the widths are where a wrong read hides.
@objc final class ScalarReturnTarget: NSObject {
  @objc func returnsTrue() -> Bool { true }
  @objc func returnsFalse() -> Bool { false }
  @objc func returnsChar() -> Int8 { -1 }
  @objc func returnsInt() -> Int32 { 1_000_000 }
  @objc func returnsUnsignedLongLong() -> UInt64 { 18_000_000_000_000_000_000 }
  @objc func returnsDouble() -> Double { 2.5 }
  @objc func doubled(_ value: Int) -> Int { value * 2 }
}

/// A target with more object arguments than any Foundation method takes, so the arbitrary-
/// arity path can be exercised without a private framework.
@objc final class ManyArgumentTarget: NSObject {
  @objc private(set) var received = 0

  @objc func a(_ a: String, b: String, c: String, d: String, e: String, f: String) -> String {
    received = 6
    return [a, b, c, d, e, f].joined(separator: "-")
  }
}

@Suite("Invocation argument encoding")
struct ArgumentEncodingTests {

  /// Primitives are unboxed to the method's DECLARED width, not the caller's.
  ///
  /// This is what the send path needs: IMCore's message constructor mixes objects, an
  /// integer flags word and an NSRange in one eleven-argument selector. Writing an
  /// NSNumber's pointer where an integer belongs does not fail: it builds a message whose
  /// flags are a heap address.
  @Test("integers of every width round-trip")
  func integerWidths() throws {
    let target = TypedArgumentTarget()

    _ = try IMCoreRuntime.invoke(target, "takeInt:", [42])
    #expect(target.lastInt == 42)

    // The one that would break under a narrow write: a value that does not fit in 32
    // bits. IMCore's flag words are `long long`.
    _ = try IMCoreRuntime.invoke(target, "takeLongLong:", [0x0000_0003_0000_0005 as Int64])
    #expect(target.lastLongLong == 0x0000_0003_0000_0005)

    // The real flag constants from the Objective-C helper: 0x100005 plain, 0x10000d with a
    // subject, 0x300005 for an audio message.
    for flags in [0x100005, 0x10000d, 0x300005] {
      _ = try IMCoreRuntime.invoke(target, "takeLongLong:", [Int64(flags)])
      #expect(target.lastLongLong == Int64(flags))
    }
  }

  @Test("booleans and doubles round-trip")
  func otherPrimitives() throws {
    let target = TypedArgumentTarget()
    _ = try IMCoreRuntime.invoke(target, "takeBool:", [true])
    #expect(target.lastBool == true)
    _ = try IMCoreRuntime.invoke(target, "takeBool:", [false])
    #expect(target.lastBool == false)

    _ = try IMCoreRuntime.invoke(target, "takeDouble:", [2.5])
    #expect(target.lastDouble == 2.5)
  }

  /// `associatedMessageRange:` takes an NSRange, which has to arrive as an NSValue and be
  /// copied by bytes.
  @Test("a struct passes as NSValue")
  func structArgument() throws {
    let target = TypedArgumentTarget()
    _ = try IMCoreRuntime.invoke(
      target, "takeRange:", [NSValue(range: NSRange(location: 3, length: 7))]
    )
    #expect(target.lastRange.location == 3)
    #expect(target.lastRange.length == 7)
  }

  /// An NSValue carrying a different struct would silently write the wrong layout, so its
  /// declared type is checked against the method's first.
  @Test("a mismatched struct is refused")
  func mismatchedStruct() {
    let target = TypedArgumentTarget()
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.invoke(
        target, "takeRange:", [NSValue(point: NSPoint(x: 1, y: 2))]
      )
    }
  }

  @Test("a primitive parameter refuses a non-number")
  func wrongKind() {
    let target = TypedArgumentTarget()
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.invoke(target, "takeInt:", ["not a number"])
    }
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.invoke(target, "takeRange:", [42])
    }
  }

  /// Objects and primitives interleaved, which is the actual shape of the send path.
  @Test("mixed object and primitive arguments")
  func mixed() throws {
    let target = TypedArgumentTarget()
    let result = try IMCoreRuntime.invoke(
      target, "mixText:flags:subject:range:",
      ["hello", 0x100005 as Int64, NSNull(), NSValue(range: NSRange(location: 0, length: 5))]
    )
    #expect(result as? String == "hello/1048581/nil/0,5")
  }
}

/// Methods with an `id *` parameter, the shape LinkPresentation answers attachments through.
@objc final class OutParameterTarget: NSObject {
  @objc func joined(_ text: String, extra: AutoreleasingUnsafeMutablePointer<AnyObject?>)
    -> String
  {
    extra.pointee = [text, text] as NSArray
    return text + "!"
  }

  @objc func untouched(_ extra: AutoreleasingUnsafeMutablePointer<AnyObject?>) -> Bool { true }
}

/// Methods covering every argument kind the IMCore constructors use.
@objc final class TypedArgumentTarget: NSObject {
  @objc private(set) var lastInt: Int32 = 0
  @objc private(set) var lastLongLong: Int64 = 0
  @objc private(set) var lastBool = false
  @objc private(set) var lastDouble: Double = 0
  @objc private(set) var lastRange = NSRange(location: 0, length: 0)

  @objc func takeInt(_ value: Int32) { lastInt = value }
  @objc func takeLongLong(_ value: Int64) { lastLongLong = value }
  @objc func takeBool(_ value: Bool) { lastBool = value }
  @objc func takeDouble(_ value: Double) { lastDouble = value }
  @objc func takeRange(_ value: NSRange) { lastRange = value }

  @objc func mixText(
    _ text: String, flags: Int64, subject: String?, range: NSRange
  ) -> String {
    "\(text)/\(flags)/\(subject ?? "nil")/\(range.location),\(range.length)"
  }
}

/// Records whether an Objective-C method reached through `CompletionBridge` was invoked on
/// the main thread, and fires its completion block from a background queue as IMCore does.
@objc final class MainThreadProbe: NSObject, @unchecked Sendable {
  @objc private(set) var invokedOnMainThread = false

  @objc func probe(_ completion: @escaping @convention(block) @Sendable () -> Void) {
    invokedOnMainThread = Thread.isMainThread
    DispatchQueue.global().async { completion() }
  }
}

/// IMCore requires the main thread and enforces it with `dispatch_assert_queue()`, which
/// raises `EXC_BREAKPOINT`: `__builtin_trap`, not an `NSException`. No `@try/@catch` catches
/// it and the process dies. Measured: a send from a cooperative-pool thread delivered the
/// message and then took Messages down.
///
/// The guarantee is STRUCTURAL rather than defensive. `IMCoreBridge`, `IMChatHistory`,
/// `IMCoreQueries`, `IMStickerRemoval`, `FindMyBridge`, `FaceTimeBridge`, and
/// `HelperDispatch.perform` are `@MainActor`, so the compiler places every IMCore call on the
/// main actor and the hop happens once per request at the boundary.
///
/// `IMCoreRuntimeBarrierPolicyTests.everyAsyncHelperRunsOnMainActor` enforces that no
/// `nonisolated async` helper slips back in (under Swift 6.1, calling one from `@MainActor`
/// hops onto the cooperative pool and gives `CompletionBridge.call` a `nil` `#isolation`).
@Suite("Main actor isolation")
struct MainActorIsolationTests {

  /// `IMCoreBridge` is main-actor isolated.
  @Test("the bridge runs on the main actor")
  @MainActor
  func bridgeIsMainActorIsolated() {
    let bridge = IMCoreBridge.shared
    #expect(Thread.isMainThread)
    _ = bridge
  }

  /// Reaching a `@MainActor` completion call from off the main actor hops onto main for the
  /// Objective-C invoke while suspending rather than blocking the calling thread.
  @Test("CompletionBridge.call inherits @MainActor isolation from its caller")
  func completionBridgeStaysOnMainActor() async {
    let probe = MainThreadProbe()
    let onMain = await Task.detached {
      await Self.invokeOnMainActor(probe)
    }.value
    #expect(onMain)
    #expect(probe.invokedOnMainThread)
  }

  @MainActor
  private static func invokeOnMainActor(_ probe: MainThreadProbe) async -> Bool {
    let reply = await CompletionBridge.call(probe, "probe:", shape: .none, timeout: .seconds(5))
    return reply.outcome.didComplete && Thread.isMainThread
  }
}

// MARK: - Completion blocks

/// Records what it was handed, and holds onto it the way IMCore does.
@objc final class BlockTarget: NSObject, @unchecked Sendable {
  @objc private(set) var blockClassName = ""
  @objc private(set) var invocations = 0
  /// Deliberately stored rather than called, which is what makes the frame-lifetime
  /// question real: IMCore's completions fire long after the call returns.
  private var stored: (() -> Void)?

  /// `@convention(block)`, not a bare Swift closure.
  ///
  /// A plain `() -> Void` parameter is bridged into a Swift closure on the way in, and
  /// asking THAT for its class answers `__SwiftValue`: the box, not the block. Declaring
  /// the block convention keeps the pointer we were actually handed.
  @objc func takeCompletion(_ completion: @escaping @convention(block) () -> Void) {
    blockClassName = String(
      cString: object_getClassName(unsafeBitCast(completion, to: AnyObject.self))
    )
    stored = completion
  }

  /// Untyped parameter, so the method encodes as `@` rather than `@?`.
  ///
  /// Stands in for a private selector whose encoding lost the `?`: `generateMedia:` lives
  /// in a plugin bundle that only loads inside Messages, so its encoding cannot be checked
  /// from here.
  @objc func takeUntyped(_ value: Any) {
    blockClassName = String(cString: object_getClassName(value as AnyObject))
    stored = (value as AnyObject) as? (() -> Void)
  }

  func fire() {
    stored?()
    invocations += 1
  }
}

/// What `BBInvoke` does with a completion handler.
///
/// READ THIS BEFORE TREATING THESE AS REGRESSION GUARDS. Two of the four are
/// CHARACTERIZATION tests: they record a property that holds today and would not fail if the
/// copy in `BBSetArgument` were removed.
///
/// The reason is worth keeping, because it corrects a wrong diagnosis that was briefly
/// written into this codebase. Objective-C blocks are stack-allocated by default, so handing
/// one to a callee that stores it is a use-after-free unless it is copied, and `BBInvoke`
/// hands blocks to callees that store them. But **Swift does not produce stack blocks**:
/// measured on this toolchain, a `@convention(block)` closure is `__NSMallocBlock__` whether
/// it captures anything or not. So every call site in this helper was already safe, and the
/// copy is discipline at an `unsafeBitCast` boundary rather than a fix for a live crash.
///
/// `nonBlockInBlockSlot` and `nilCompletion` are real tests of the argument handling.
@Suite("Completion blocks")
struct BlockArgumentTests {

  /// CHARACTERIZATION. The block reaches the callee as a heap block and outlives the frame
  /// that built it. Would not fail without the copy; see the suite note.
  @Test("a completion arrives on the heap and outlives its frame")
  func blockIsOnTheHeap() throws {
    let target = BlockTarget()
    nonisolated(unsafe) var fired = false

    // Built inside a scope that returns before anything fires it.
    func handOff() throws {
      let block: @convention(block) () -> Void = { fired = true }
      try IMCoreRuntime.invoke(
        target, "takeCompletion:", [unsafeBitCast(block, to: AnyObject.self)]
      )
    }
    try handOff()

    #expect(target.blockClassName != "__NSStackBlock__")
    // The property the class name stands for, and the one that would actually catch
    // `BBInvoke` mangling the argument.
    target.fire()
    #expect(fired)
    #expect(target.invocations == 1)
  }

  /// CHARACTERIZATION, for the case a declaration-only check would miss: the method
  /// encodes its parameter as plain `@`, so only inspecting the value identifies it as a
  /// block.
  @Test("a block is recognized even where the signature says only `@`")
  func blockWithoutTheEncoding() throws {
    let target = BlockTarget()
    func handOff() throws {
      let block: @convention(block) () -> Void = {}
      try IMCoreRuntime.invoke(
        target, "takeUntyped:", [unsafeBitCast(block, to: AnyObject.self)]
      )
    }
    try handOff()
    #expect(target.blockClassName != "__NSStackBlock__")
  }

  /// A real guard on the branch this added. A completion slot handed something that is not
  /// a block must be NAMED, not passed through and not copied: `-copy` on an object that
  /// does not implement NSCopying raises, and inside Messages an uncaught ObjC exception
  /// is `abort()`.
  @Test("a non-block in a block slot is refused rather than copied")
  func nonBlockInBlockSlot() {
    let target = BlockTarget()
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.invoke(target, "takeCompletion:", ["not a block"])
    }
    // Refused before the call, not after it.
    #expect(target.blockClassName.isEmpty)
  }

  /// An explicit nil completion still passes through. Several IMCore selectors accept one,
  /// and `NSNull` is how this transport spells it: the new block branch must not start
  /// rejecting them.
  @Test("an explicit nil completion is still accepted")
  func nilCompletion() throws {
    let target = BlockTarget()
    try IMCoreRuntime.invoke(target, "takeUntyped:", [NSNull()])
    #expect(target.invocations == 0)
  }

  /// Private frameworks such as Stickers and Polls can be loaded lazily via `dlopen` after
  /// an earlier lookup returned nil. A miss must never be cached permanently.
  @Test("A class registered after a miss is resolved rather than hidden by a cached nil")
  func classMissIsNotCached() throws {
    let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    let uniqueName = "BBDynamicRuntimeClass_\(suffix)"
    #expect(IMCoreRuntime.lookUpClass(uniqueName) == nil)

    let allocated: AnyClass = try #require(objc_allocateClassPair(NSObject.self, uniqueName, 0))
    objc_registerClassPair(allocated)

    #expect(IMCoreRuntime.lookUpClass(uniqueName) != nil)
  }

  private final class RetainingFamilyTarget: NSObject {
    @objc func _newToken() -> NSObject { NSObject() }
    @objc func newestToken() -> NSObject { NSObject() }
  }

  /// Under Clang ARC method family rules, leading underscores are ignored, so `-_newChatItems`
  /// is in the `new` family and returns a +1 retained object. Both `send` and `invoke` must
  /// consume that +1 rather than leaking it inside Messages.app, while +0 selectors whose
  /// prefix is followed by a lowercase letter (`newest*`) stay unretained.
  @Test("Retaining selector families do not leak in send or invoke")
  func retainingSelectorFamiliesAreBalanced() throws {
    for retaining in [
      "_newChatItems", "new", "newObject", "copy", "copyWithZone:", "_copyItems",
      "mutableCopy", "mutableCopyWithZone:",
    ] {
      #expect(IMCoreRuntime.selectorReturnsRetained(retaining), "\(retaining) should be retained")
    }
    for nonRetaining in [
      "newestMessage", "copyright", "copying", "description", "uppercaseString", "init",
    ] {
      #expect(
        !IMCoreRuntime.selectorReturnsRetained(nonRetaining),
        "\(nonRetaining) must not be treated as retained")
    }

    let target = RetainingFamilyTarget()
    weak var fromSend: AnyObject?
    weak var fromInvoke: AnyObject?
    weak var fromNonRetainingSend: AnyObject?
    weak var fromNonRetainingInvoke: AnyObject?

    autoreleasepool {
      fromSend = try? IMCoreRuntime.send(target, "_newToken")
      fromInvoke = try? IMCoreRuntime.invoke(target, "_newToken")
      fromNonRetainingSend = try? IMCoreRuntime.send(target, "newestToken")
      fromNonRetainingInvoke = try? IMCoreRuntime.invoke(target, "newestToken")
    }

    #expect(fromSend == nil, "`IMCoreRuntime.send` leaked a +1 `_new*` return value")
    #expect(fromInvoke == nil, "`IMCoreRuntime.invoke` leaked a +1 `_new*` return value")
    #expect(fromNonRetainingSend == nil)
    #expect(fromNonRetainingInvoke == nil)
  }

  private final class QualifiedAndThrowingTarget: NSObject {
    @objc func takeConstCString(_ value: UnsafePointer<CChar>?) -> Bool {
      value == nil
    }
    @objc func initialValue() -> NSObject { NSObject() }
  }

  @Test("create refuses selectors outside the Objective-C init family")
  func createRejectsNonInitSelectors() {
    #expect(throws: IMCoreLookupError.self) {
      _ = try IMCoreRuntime.create(NSObject.self, "description")
    }
    #expect(throws: IMCoreLookupError.self) {
      _ = try IMCoreRuntime.create(QualifiedAndThrowingTarget.self, "initialValue")
    }
  }

  @Test("invoke strips Objective-C type qualifiers such as const on pointer arguments")
  func invokeStripsTypeQualifiers() throws {
    let target = QualifiedAndThrowingTarget()
    // `UnsafePointer<CChar>?` encodes as `r*` (`const char *`); stripping `r` lets `NSNull()`
    // match the `*` pointer branch cleanly.
    let result = try IMCoreRuntime.invoke(target, "takeConstCString:", [NSNull()]) as? Bool
    #expect(result == true)
  }
}
