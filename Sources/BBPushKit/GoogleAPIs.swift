//  GoogleAPIs
//  One thin, typed client per Google REST service that setup and rule repair call.
//
//  Each owns three things that were spelled at every call site: its base URL, the host its
//  long-running operations are polled on, and how its listings page. The provisioner is left
//  as the sequence of steps.
//
//  **An operation is polled on the service that started it**, and that is why
//  `awaitOperation` is a member of the client rather than a function taking a host: polling a
//  Service Usage operation on Cloud Resource Manager answers 404 on every step after project
//  creation, so enabling the APIs appeared to hang and then timed out blaming the wrong thing.
//  A caller cannot pick the wrong host when it never names one.
//
//  **A listing follows `nextPageToken` to the end.** Google pages every list it serves, and
//  reading only the first page is a silent truncation: an account with more Firebase projects
//  than one page holds saw an incomplete picker, and a project with more service accounts than
//  IAM's default page (twenty) could fail to find its Firebase Admin account at all.

import BBCore
import Foundation

// MARK: - Shared shapes

/// A long-running operation, as every one of these services reports it.
struct GoogleOperation: Decodable {
  struct Failure: Decodable { let message: String? }
  let name: String?
  let done: Bool?
  let error: Failure?
}

/// One page of a listing: the items under the service's own key, and the token for the next.
protocol GooglePage: Decodable {
  associatedtype Item: Decodable
  var items: [Item] { get }
  var nextPageToken: String? { get }
}

/// A Google REST service: where it lives, which is also where its operations are polled.
protocol GoogleService: Sendable {
  var api: GoogleAPIClient { get }
  static var base: String { get }
}

extension GoogleService {

  func url(_ path: String) -> String { "\(Self.base)/\(path)" }

  /// The most pages a listing is followed through. Far beyond any real account, and a bound
  /// on a server that kept answering with a token.
  static var pageLimit: Int { 100 }

  /// Every item of a listing, following `nextPageToken` until Google stops sending one.
  ///
  /// - Throws: `GoogleAPIError.decodingFailed` when a token repeats or the listing runs past
  ///   `pageLimit` pages: an answer this build cannot finish reading is reported as that,
  ///   not returned as the part it did read.
  func paginated<Page: GooglePage>(
    _ page: Page.Type, at path: String, query: [String: String] = [:], describing call: String
  ) async throws -> [Page.Item] {
    var items: [Page.Item] = []
    var seen: Set<String> = []
    var token: String?
    for _ in 0..<Self.pageLimit {
      var components = URLComponents(string: url(path))
      var queryItems = query.sorted { $0.key < $1.key }.map(URLQueryItem.init)
      if let token { queryItems.append(URLQueryItem(name: "pageToken", value: token)) }
      components?.queryItems = queryItems.isEmpty ? nil : queryItems
      guard let pageURL = components?.string else {
        throw GoogleAPIError.transportFailed(reason: "\(path) does not make a URL")
      }
      let data = try await api.send(method: "GET", url: pageURL)
      let decoded = try GoogleAPIClient.decode(Page.self, from: data, describing: call)
      items += decoded.items
      guard let next = decoded.nextPageToken, !next.isEmpty else { return items }
      guard seen.insert(next).inserted else {
        throw GoogleAPIError.decodingFailed(reason: "\(call) repeated a page token")
      }
      token = next
    }
    throw GoogleAPIError.decodingFailed(
      reason: "\(call) ran past \(Self.pageLimit) pages without finishing")
  }

  /// Waits for the operation `response` started, polled on this service.
  ///
  /// Nil when there is nothing to wait for: the call finished inline. Otherwise the finished
  /// operation, whose `response` a caller may read.
  ///
  /// Escalating, not a flat three seconds. Most of these operations finish within a second
  /// or two of the first poll, and a fixed interval would spend the same three seconds
  /// waiting on every one of them, in a flow whose slowness is its main usability problem.
  @discardableResult
  func awaitOperation(
    startedBy response: Data, step: String, timeout: Duration = .seconds(180)
  ) async throws -> Data? {
    guard let name = try Self.operationName(in: response) else { return nil }
    let finished = try await poll(
      .escalating(by: .milliseconds(500), upTo: .seconds(3)), within: timeout
    ) { _ -> Data? in
      let poll = try await api.send(method: "GET", url: url(name))
      // A poll answer this build cannot read fails as what it is, rather than polling on
      // until the timeout and blaming the step for being slow.
      let operation = try GoogleAPIClient.decode(
        GoogleOperation.self, from: poll, describing: "polling \(step)")
      guard operation.done == true else { return nil }
      if let message = operation.error?.message {
        throw ProvisioningError.projectCreationFailed(reason: message)
      }
      return poll
    }
    guard let finished else { throw ProvisioningError.operationTimedOut(step: step) }
    return finished
  }

  /// The name of the operation a call started, or nil when it completed inline.
  static func operationName(in response: Data) throws -> String? {
    // Both fields optional, so this only fails on a body that is not JSON at all, and a
    // call that answered with one is not "completed inline", it is broken.
    let operation = try GoogleAPIClient.decode(
      GoogleOperation.self, from: response, describing: "reading an operation")
    if operation.done == true { return nil }
    // Service Usage answers an already-enabled API with this sentinel instead of a real
    // operation name, and polling it answers 404.
    if operation.name?.hasSuffix("DONE_OPERATION") == true { return nil }
    return operation.name
  }

  static func json(_ object: Any) throws -> Data {
    try JSONSerialization.data(withJSONObject: object)
  }
}

// MARK: - Cloud Resource Manager

struct ResourceManagerAPI: GoogleService {
  static let base = "https://cloudresourcemanager.googleapis.com/v3"
  let api: GoogleAPIClient

  func createProject(id: String, displayName: String) async throws {
    let response = try await api.send(
      method: "POST", url: url("projects"),
      body: try Self.json(["projectId": id, "displayName": displayName]))
    try await awaitOperation(startedBy: response, step: "project creation")
  }
}

// MARK: - Service Usage

struct ServiceUsageAPI: GoogleService {
  static let base = "https://serviceusage.googleapis.com/v1"
  let api: GoogleAPIClient

  /// Enables every service in ONE call: `:batchEnable` takes the whole list and returns a
  /// single operation, where one at a time cost a POST and a polling loop per service.
  func enable(_ services: [String], on projectId: String) async throws {
    let response = try await api.send(
      method: "POST", url: url("projects/\(projectId)/services:batchEnable"),
      body: try Self.json(["serviceIds": services]))
    try await awaitOperation(startedBy: response, step: "enabling the required APIs")
  }
}

// MARK: - IAM

struct IAMAPI: GoogleService {
  static let base = "https://iam.googleapis.com/v1"
  let api: GoogleAPIClient

  struct ServiceAccount: Decodable {
    let email: String?
    let uniqueId: String?
    let displayName: String?
  }

  struct Key: Decodable {
    let name: String?
    let keyType: String?
  }

  private struct AccountPage: GooglePage {
    let accounts: [ServiceAccount]?
    let nextPageToken: String?
    var items: [ServiceAccount] { accounts ?? [] }
  }

  /// Every service account on the project, across every page.
  func serviceAccounts(in projectId: String) async throws -> [ServiceAccount] {
    try await paginated(
      AccountPage.self, at: "projects/\(projectId)/serviceAccounts",
      query: ["pageSize": "100"], describing: "listing service accounts")
  }

  /// The account's user-managed keys. `keys.list` is not paged: an account holds at most
  /// ten user-managed keys, and the method has no page token.
  func userManagedKeys(in projectId: String, account: String) async throws -> [Key] {
    struct Keys: Decodable { let keys: [Key]? }
    let response = try await api.send(
      method: "GET",
      url: url("projects/\(projectId)/serviceAccounts/\(account)/keys?keyTypes=USER_MANAGED"))
    return try GoogleAPIClient.decode(Keys.self, from: response, describing: "listing keys")
      .keys ?? []
  }

  /// Mints a key, answering with Google's response as it arrived: the key's private half is
  /// in it, and nothing else ever hands it back.
  func createKey(in projectId: String, account: String) async throws -> Data {
    try await api.send(
      method: "POST", url: url("projects/\(projectId)/serviceAccounts/\(account)/keys"),
      body: try Self.json(["privateKeyType": "TYPE_GOOGLE_CREDENTIALS_FILE"]))
  }

  /// Deletes a key by its resource name (`projects/…/serviceAccounts/…/keys/…`).
  func deleteKey(named name: String) async throws {
    try await api.send(method: "DELETE", url: url(name))
  }
}

// MARK: - Firebase Management

struct FirebaseManagementAPI: GoogleService {
  static let base = "https://firebase.googleapis.com/v1beta1"
  let api: GoogleAPIClient

  struct Project: Decodable {
    let projectId: String
    let displayName: String?
    let projectNumber: String?
    let state: String?
  }

  struct AndroidApp: Decodable {
    let name: String?
    let packageName: String?
  }

  private struct ProjectPage: GooglePage {
    let results: [Project]?
    let nextPageToken: String?
    var items: [Project] { results ?? [] }
  }

  private struct AppPage: GooglePage {
    let apps: [AndroidApp]?
    let nextPageToken: String?
    var items: [AndroidApp] { apps ?? [] }
  }

  /// Every Firebase project the signed-in account can see, across every page.
  func projects() async throws -> [Project] {
    try await paginated(
      ProjectPage.self, at: "projects", query: ["pageSize": "100"],
      describing: "listing Firebase projects")
  }

  /// Whether the project still answers. Throws what Google said when it does not.
  func project(_ projectId: String) async throws {
    try await api.send(method: "GET", url: url("projects/\(projectId)"))
  }

  func addFirebase(to projectId: String) async throws {
    let response = try await api.send(
      method: "POST", url: url("projects/\(projectId):addFirebase"), body: Data("{}".utf8))
    try await awaitOperation(startedBy: response, step: "adding Firebase")
  }

  /// Every Android app registered on the project, across every page.
  func androidApps(in projectId: String) async throws -> [AndroidApp] {
    try await paginated(
      AppPage.self, at: "projects/\(projectId)/androidApps", query: ["pageSize": "100"],
      describing: "listing apps")
  }

  /// Registers an app, answering with Google's response as it arrived: sometimes the app,
  /// sometimes an operation that will produce it, which only the caller can tell apart.
  func createAndroidApp(
    in projectId: String, packageName: String, displayName: String
  ) async throws -> Data {
    try await api.send(
      method: "POST", url: url("projects/\(projectId)/androidApps"),
      body: try Self.json(["packageName": packageName, "displayName": displayName]))
  }

  /// The app's `google-services.json`, wrapped as Google serves it.
  func config(ofApp appName: String) async throws -> Data {
    try await api.send(method: "GET", url: url("\(appName)/config"))
  }
}

// MARK: - Firestore

struct FirestoreAdminAPI: GoogleService {
  static let base = "https://firestore.googleapis.com/v1"
  let api: GoogleAPIClient

  /// Creates the project's `(default)` database and waits for it.
  func createDefaultDatabase(in projectId: String, locationId: String) async throws {
    let response = try await api.send(
      method: "POST", url: url("projects/\(projectId)/databases?databaseId=(default)"),
      body: try Self.json(["type": "FIRESTORE_NATIVE", "locationId": locationId]))
    try await awaitOperation(startedBy: response, step: "creating Firestore")
  }
}

// MARK: - Firebase Rules

struct FirebaseRulesAPI: GoogleService {
  static let base = "https://firebaserules.googleapis.com/v1"
  let api: GoogleAPIClient

  /// The ruleset a release serves, by name.
  func rulesetName(released release: String) async throws -> String {
    struct Release: Decodable { let rulesetName: String }
    let response = try await api.send(method: "GET", url: url(release))
    return try GoogleAPIClient.decode(
      Release.self, from: response, describing: "reading the \(release) release"
    ).rulesetName
  }

  /// The first source file of a ruleset.
  func source(ofRuleset name: String) async throws -> String {
    struct Ruleset: Decodable {
      struct Source: Decodable {
        struct File: Decodable { let content: String }
        let files: [File]
      }
      let source: Source
    }
    let response = try await api.send(method: "GET", url: url(name))
    let decoded = try GoogleAPIClient.decode(
      Ruleset.self, from: response, describing: "reading the released ruleset")
    guard let content = decoded.source.files.first?.content else {
      throw GoogleAPIError.decodingFailed(reason: "ruleset carried no source")
    }
    return content
  }

  /// Creates a ruleset of one file and answers with its name.
  func createRuleset(in projectId: String, file: String, content: String) async throws -> String {
    struct Created: Decodable { let name: String }
    let response = try await api.send(
      method: "POST", url: url("projects/\(projectId)/rulesets"),
      body: try Self.json(["source": ["files": [["name": file, "content": content]]]]))
    return try GoogleAPIClient.decode(
      Created.self, from: response, describing: "creating a ruleset"
    )
    .name
  }

  /// Points an existing release at a ruleset. `UpdateReleaseRequest` wraps the resource.
  func updateRelease(_ release: String, toRuleset ruleset: String) async throws {
    try await api.send(
      method: "PATCH", url: url(release),
      body: try Self.json(["release": ["name": release, "rulesetName": ruleset]]))
  }

  /// Creates a release. `projects.releases.create` takes the bare `Release`, NOT the wrapped
  /// update request: sending the PATCH body here is accepted and silently releases nothing,
  /// which would leave the project on Firebase's default rules.
  func createRelease(_ release: String, in projectId: String, ruleset: String) async throws {
    try await api.send(
      method: "POST", url: url("projects/\(projectId)/releases"),
      body: try Self.json(["name": release, "rulesetName": ruleset]))
  }
}
