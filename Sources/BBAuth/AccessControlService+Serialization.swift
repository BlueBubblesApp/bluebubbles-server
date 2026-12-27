//  AccessControlService+Serialization
//  The `security/*` and `auth/*` routes' wire shapes, projected from the records the two
//  services vend.
//
//  Beside the services rather than in the handlers, so a handler stays parse, call,
//  serialize, and so the projection is one step a test reaches without HTTP. Each answer is a
//  `ResponseShape` (`SecurityResponses`, `AuthResponses`): the type the route declares, which
//  the document's schema is read off. Every date is epoch milliseconds.

import BBCore
import BBRouteContract
import Foundation

extension AccessControlService {

  package static func serialize(_ client: BlockedClient) -> BlockedClientResponse {
    BlockedClientResponse(
      id: client.id.uuidString, address: client.address, reason: client.reason,
      failureCount: client.failureCount, firstSeenAt: client.firstSeen.epochMilliseconds,
      lastSeenAt: client.lastSeen.epochMilliseconds,
      blockedAt: client.blockedAt.epochMilliseconds, isPermanent: client.isPermanent,
      expiresAt: client.expiresAt?.epochMilliseconds)
  }

  package static func serialize(_ client: AllowedClient) -> AllowedClientResponse {
    AllowedClientResponse(
      id: client.id.uuidString, cidr: client.cidr,
      createdAt: client.createdAt.epochMilliseconds, note: client.note)
  }

  /// A failure whose client address could not be established is exactly the degraded case
  /// the policy plans for, and it still belongs in the record, without an `address`.
  package static func serialize(_ failure: AuthFailureRecord) -> AuthFailureResponse {
    AuthFailureResponse(
      id: failure.id.uuidString, address: failure.address, at: failure.at.epochMilliseconds,
      path: failure.path, reason: failure.reason)
  }
}

extension TokenAuthService {

  /// Shown once: the secret is stored hashed, so the server itself cannot reissue it.
  package static func serialize(_ credentials: ClientCredentials) -> AuthCredentialsResponse {
    AuthCredentialsResponse(
      clientId: credentials.clientId, clientSecret: credentials.clientSecret)
  }

  package static func serialize(_ grant: AccessTokenGrant) -> AuthTokenResponse {
    AuthTokenResponse(
      accessToken: grant.accessToken, tokenType: grant.tokenType, expiresIn: grant.expiresIn,
      scope: grant.scope)
  }
}
