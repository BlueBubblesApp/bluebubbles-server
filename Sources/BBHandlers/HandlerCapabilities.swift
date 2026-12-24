//  HandlerCapabilities
//  The capabilities only a handler composes.
//
//  `BBInterfaces/Capabilities.swift` holds the protocols three consumers share: the
//  handlers, the composition root and the SwiftUI app. These are composed by handlers
//  alone: the security routes, the token-auth routes, the MCP route and the capability
//  report. Keeping them there
//  made the domain layer import the auth module to name protocols nothing in it used, so
//  they live here,
//  next to their only composers. The container still conforms in the composition root.
//
//  A protocol the app implements and a handler consumes (`UpdateInstalling`) is not one of
//  these: that is exactly what `Capabilities.swift` is for.

import BBAuth
import BBInterfaces
import Foundation

package protocol AccessControlProviding: Sendable {
  var accessControl: AccessControlService { get }
}

package protocol TokenAuthProviding: Sendable {
  var tokenAuth: TokenAuthService { get }
}

/// What answers the MCP route, while the MCP service runs.
///
/// Nil when the service is not running, which is what `RouteGate.mcp` asks: a service
/// publishes its endpoint on start and withdraws it on stop, so the question is asked per
/// request and the answer needs no restart.
package protocol MCPEndpointProviding: Sendable {
  func mcpEndpoint() async -> (any MCPEndpointServing)?
}

/// What `GET /api/v2/server/capabilities` reports: every capability, assessed against this
/// server as it is now.
///
/// A capability rather than the three reads it is made of, because one of them is the
/// Private API client, which no handler holds (`HandlerBoundaryPolicyTests`). The container
/// assembles the report from what it already has; see `CapabilityReport.current`.
package protocol CapabilityReportProviding: Sendable {
  func capabilityReport() async -> CapabilityReport
}
