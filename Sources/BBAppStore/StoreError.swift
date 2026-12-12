//  StoreError
//  What the `app.db` repositories refuse, in this module's own vocabulary.
//
//  Same shape and same reason as `BBMedia.UploadError`: these repositories cannot throw
//  `InterfaceError`, because the domain layer depends on this module, so this module cannot
//  name the domain layer's error type without a cycle.
//
//  Moving `InterfaceError` down into `BBCore` so everyone could throw it is turned down:
//  `BBInterfaces/CLAUDE.md` makes "this layer has its own vocabulary" a rule, and the answer
//  to a new module boundary is a vocabulary for the new module, not one shared type that
//  every layer reaches for.
//
//  The translation lives in `BBHandlers/StoreError+HTTP.swift`, and is held to exactly the
//  responses these cases produced before the split — including the pairing that looks wrong
//  and is the contract: 404 reports "Database Error".

import BBCore
import Foundation

package enum StoreError: BBError, Equatable, CustomStringConvertible {
  /// A row the caller named by id is not there. Which table, never a wire sentence: what a
  /// client reads for each is the HTTP translation's to say, so this module holds no copy of
  /// the reference's wording.
  case notFound(Record)
  case invalidRequest(String)

  /// The tables a caller can name a missing row of.
  package enum Record: String, Sendable, Equatable {
    case webhook
  }

  package var description: String { body }

  package var code: String {
    switch self {
    case .notFound: "store.not_found"
    case .invalidRequest: "store.invalid_request"
    }
  }

  package var domain: Subsystem { .store }

  package var title: String {
    switch self {
    case .notFound: "Not found"
    case .invalidRequest: "That request cannot be carried out"
    }
  }

  package var body: String {
    switch self {
    case .notFound(.webhook): "No webhook is registered with that ID."
    case .invalidRequest(let message): message
    }
  }
}
