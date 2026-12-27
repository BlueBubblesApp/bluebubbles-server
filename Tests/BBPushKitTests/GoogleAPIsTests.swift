//  GoogleAPIsTests
//  Listings read to the last page, and operations polled where they were started.
//
//  Answered by `FakeHTTPTransport`; real Google cannot be reached from a test, so what is
//  pinned is what this build asks for and how it reads the answers. Every project, account
//  and token here is synthetic.

import BBHTTPClient
import BBTestCore
import Foundation
import Testing

@testable import BBPushKit

@Suite("Google API clients")
struct GoogleAPIsTests {

  private func client(_ transport: FakeHTTPTransport) -> GoogleAPIClient {
    GoogleAPIClient(http: transport, tokens: StaticTokenProvider(value: "token"))
  }

  private static func query(_ request: HTTPRequest, _ name: String) -> String? {
    URLComponents(url: request.url, resolvingAgainstBaseURL: false)?
      .queryItems?.first { $0.name == name }?.value
  }

  // MARK: - Pagination

  @Test("A listing follows nextPageToken to the last page, in order")
  func followsEveryPage() async throws {
    let transport = FakeHTTPTransport { request in
      switch Self.query(request, "pageToken") {
      case nil:
        try .json(["results": [["projectId": "p1"]], "nextPageToken": "two"])
      case "two":
        try .json([
          "results": [["projectId": "p2"], ["projectId": "p3"]], "nextPageToken": "three",
        ])
      default:
        // The last page carries no token at all, the way Google ends a listing.
        try .json(["results": [["projectId": "p4"]]])
      }
    }

    let projects = try await FirebaseManagementAPI(api: client(transport)).projects()

    #expect(projects.map(\.projectId) == ["p1", "p2", "p3", "p4"])
    #expect(transport.requests.map { Self.query($0, "pageToken") } == [nil, "two", "three"])
    // The page size is asked for on every page, not only the first.
    #expect(transport.requests.allSatisfy { Self.query($0, "pageSize") == "100" })
  }

  @Test("An empty page token ends a listing, as an absent one does")
  func emptyTokenEnds() async throws {
    let transport = FakeHTTPTransport { _ in
      try .json(["accounts": [["email": "a@p.iam.gserviceaccount.com"]], "nextPageToken": ""])
    }
    let accounts = try await IAMAPI(api: client(transport)).serviceAccounts(in: "p")
    #expect(accounts.count == 1)
    #expect(transport.requests.count == 1)
  }

  @Test("The provisioner finds the Admin account on a later page of service accounts")
  func adminAccountOnALaterPage() async throws {
    // Twenty-one accounts is past IAM's default page: the first page alone would never
    // have shown the one setup needs.
    let transport = FakeHTTPTransport { request in
      if Self.query(request, "pageToken") == nil {
        let others = (1...20).map { ["email": "svc\($0)@p.iam.gserviceaccount.com"] }
        return try .json(["accounts": others, "nextPageToken": "next"])
      }
      return try .json([
        "accounts": [
          [
            "email": "firebase-adminsdk-fbsvc@p.iam.gserviceaccount.com",
            "uniqueId": "117", "displayName": "firebase-adminsdk",
          ]
        ]
      ])
    }
    let accounts = try await IAMAPI(api: client(transport)).serviceAccounts(in: "p")
    #expect(accounts.count == 21)
    #expect(accounts.last?.uniqueId == "117")
  }

  @Test("A page token that repeats is refused rather than read for ever")
  func repeatedTokenIsRefused() async throws {
    let transport = FakeHTTPTransport { _ in
      try .json(["apps": [["name": "projects/p/androidApps/1"]], "nextPageToken": "same"])
    }
    await #expect {
      try await FirebaseManagementAPI(api: client(transport)).androidApps(in: "p")
    } throws: { error in
      guard case .decodingFailed? = error as? GoogleAPIError else { return false }
      return true
    }
    // The first page and the one that repeated it, and no more.
    #expect(transport.requests.count == 2)
  }

  // MARK: - Operation hosts

  /// Answers the start of an operation with its name, and every poll with `done`.
  private func operationScript(named name: String) -> FakeHTTPTransport {
    FakeHTTPTransport { request in
      request.method == "GET" ? try .json(["name": name, "done": true]) : try .json(["name": name])
    }
  }

  @Test("Each service polls its operations on its own host")
  func operationsArePolledWhereTheyStarted() async throws {
    let cases: [(host: String, run: @Sendable (GoogleAPIClient) async throws -> Void)] = [
      (
        "cloudresourcemanager.googleapis.com",
        { try await ResourceManagerAPI(api: $0).createProject(id: "p", displayName: "P") }
      ),
      (
        "serviceusage.googleapis.com",
        { try await ServiceUsageAPI(api: $0).enable(["iam.googleapis.com"], on: "p") }
      ),
      (
        "firebase.googleapis.com", { try await FirebaseManagementAPI(api: $0).addFirebase(to: "p") }
      ),
      (
        "firestore.googleapis.com",
        { try await FirestoreAdminAPI(api: $0).createDefaultDatabase(in: "p", locationId: "nam5") }
      ),
    ]
    for (host, run) in cases {
      let transport = operationScript(named: "operations/op-1")
      try await run(client(transport))

      let polls = transport.requests.filter { $0.method == "GET" }
      #expect(polls.count == 1, "\(host): expected one poll")
      #expect(polls.first?.url.host == host, "\(host)'s operation was polled elsewhere")
      #expect(polls.first?.url.path.hasSuffix("/operations/op-1") == true)
    }
  }

  @Test("An operation that finished inline, or Service Usage's sentinel, is not polled")
  func inlineOperationsAreNotPolled() async throws {
    for answer: [String: Any] in [
      ["name": "operations/x", "done": true], ["name": "DONE_OPERATION"],
    ] {
      let body = try JSONSerialization.data(withJSONObject: answer)
      let transport = FakeHTTPTransport { _ in HTTPResponse(status: 200, body: body) }
      try await ServiceUsageAPI(api: client(transport)).enable(["iam.googleapis.com"], on: "p")
      #expect(transport.requests.map(\.method) == ["POST"])
    }
  }

  @Test("A finished operation that failed reports Google's message")
  func failedOperationReportsItsMessage() async throws {
    let transport = FakeHTTPTransport { request in
      request.method == "GET"
        ? try .json(["done": true, "error": ["message": "quota exceeded"]])
        : try .json(["name": "operations/op-2"])
    }
    await #expect(throws: ProvisioningError.projectCreationFailed(reason: "quota exceeded")) {
      try await ResourceManagerAPI(api: client(transport)).createProject(id: "p", displayName: "P")
    }
  }
}
