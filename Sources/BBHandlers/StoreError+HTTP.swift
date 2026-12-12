//  StoreError+HTTP
//  The app-database repositories' failures have an HTTP spelling too.
//
//  Same boundary and same reasoning as `InterfaceError+HTTP`, and held to exactly what these
//  cases produced before `BBAppStore` was split out of `BBInterfaces`: both were
//  `InterfaceError`, so the status, the error type and the envelope sentence are transcribed
//  from that file rather than chosen again here.
//
//  **That includes the pairing that looks wrong.** 404 reports `.databaseError`, not
//  `.notFound`, because that is what the reference sends and what clients have branched on
//  for years. A module boundary is not a reason for a client to see a different response.

import BBAppStore
import BBHTTPAPI
import BBSerialization
import Foundation

extension StoreError: HTTPError {
  package var status: Int {
    switch self {
    case .invalidRequest: 400
    case .notFound: 404
    }
  }

  package var errorType: ErrorType {
    switch self {
    case .invalidRequest: .validationError
    // Not `.notFound`: the reference pairs 404 with "Database Error". Odd, but shipped.
    case .notFound: .databaseError
    }
  }

  package var responseMessage: String {
    switch self {
    case .invalidRequest: BadRequest().responseMessage
    case .notFound: NotFound().responseMessage
    }
  }

  /// The reference's sentence for a missing row, which clients have always been sent; the
  /// store's own `body` is for a person reading the app.
  package var errorMessage: String {
    switch self {
    case .notFound(.webhook): ReferenceMessages.webhookNotFound
    case .invalidRequest(let message): message
    }
  }
}
