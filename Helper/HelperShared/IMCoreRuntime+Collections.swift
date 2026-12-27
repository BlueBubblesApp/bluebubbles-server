//  IMCoreRuntime+Collections
//  Shared collection normalization across injected helpers.
//
//  Split from `IMCoreRuntime.swift` so that file stays within the 1,000-line ceiling while
//  keeping one shared `collection(_:)` helper for both Messages and FaceTime bridges.

import Foundation

extension IMCoreRuntime {
  /// Normalizes an Objective-C collection (`NSArray`, `NSSet`, or Swift `Set`) into an array.
  package static func collection(_ value: AnyObject?) -> [AnyObject] {
    guard let value else { return [] }
    if let array = value as? [AnyObject] { return array }
    if let set = value as? NSSet { return set.allObjects as [AnyObject] }
    if let set = value as? Set<AnyHashable> { return set.map { $0 as AnyObject } }
    return []
  }
}
