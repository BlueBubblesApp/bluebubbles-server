//  ServiceStartupError
//  What a service throws when it cannot start for a reason it can explain.
//
//  A `BBError` rather than a bare enum, so the sentence a person reads comes from `body`
//  and never from `String(describing:)` printing the case at them.

import BBCore

package enum ServiceStartupError: BBError, CustomStringConvertible {
  case unavailable(String)

  package var description: String {
    switch self {
    case .unavailable(let reason): reason
    }
  }
}

extension ServiceStartupError {
  package var code: String { "service.unavailable" }
  package var domain: Subsystem { .services }
  package var title: String { "A service could not start" }
  package var body: String { description }
}
