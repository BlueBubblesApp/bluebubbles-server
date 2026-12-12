//  AuthResponses
//  What the `/api/v2/auth` routes answer with: a device's credentials, and an access token.
//
//  The keys are RFC 6749's (`access_token`, `expires_in`, `client_id`), which happen to be
//  `snake_case`; they are not ours to restyle.

/// A device's client credentials. The secret is shown once, here, and stored only hashed:
/// a client that loses it enrolls again.
package struct AuthCredentialsResponse: ResponseShape {
  package let clientId: String
  package let clientSecret: String

  package init(clientId: String, clientSecret: String) {
    self.clientId = clientId
    self.clientSecret = clientSecret
  }

  package static let example = Self(
    clientId: "8E1F2A3B-4C5D-4E6F-8A7B-9C0D1E2F3A4B", clientSecret: "bbcs_…")

  package static let fieldDescriptions = [
    "client_id": "The device's client id: what `POST auth/token` takes.",
    "client_secret":
      "The device's secret. Shown once, in this response, and never again: the server keeps "
      + "only its hash.",
  ]
}

/// An access token, as RFC 6749 section 5.1 describes the response.
package struct AuthTokenResponse: ResponseShape {
  package let accessToken: String
  package let tokenType: String
  package let expiresIn: Int
  package let scope: String

  package init(accessToken: String, tokenType: String, expiresIn: Int, scope: String) {
    self.accessToken = accessToken
    self.tokenType = tokenType
    self.expiresIn = expiresIn
    self.scope = scope
  }

  package static let example = Self(
    accessToken: "eyJhbGciOiJFZERTQSJ9.…", tokenType: "Bearer", expiresIn: 3_600,
    scope: "messages:read messages:write")

  package static let fieldDescriptions = [
    "access_token": "The token: send it as `Authorization: Bearer <token>`.",
    "token_type": "Always `Bearer`.",
    "expires_in": "Seconds until it stops working.",
    "scope": "What it grants, space-separated.",
  ]
}

extension ResponseDeclaration {
  /// What `POST auth/register` answers with.
  package static let authRegister = Self.object(
    AuthCredentialsResponse.self, summary: "The new device's client credentials.")

  /// What `POST auth/token` answers with.
  package static let authToken = Self.object(
    AuthTokenResponse.self,
    summary:
      "An access token for the device. Refused credentials are a 401 with one sentence for "
      + "every refusal, so a client id cannot be told from a wrong secret.")

  /// What `POST auth/rotate` answers with.
  package static let authRotate = Self.object(
    AuthCredentialsResponse.self,
    summary: "The device's new credentials. The old secret stops working at once.")

  /// What `POST auth/revoke` answers with.
  package static let authRevoke = Self.empty(
    summary: "Nothing. The device's token no longer authenticates.")
}
