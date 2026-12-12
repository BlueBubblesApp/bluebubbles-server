//  LogKeyVocabulary
//  Which metadata keys name a person, content or a place on disk, decided once.
//
//  A key is split into words (`fromAddress`, `chatGUID` and `chat_guid` alike) and each word
//  is looked up. Two suffix families buy a key back out, because they say the value is a FACT
//  about the thing rather than the thing: an aggregate suffix (`count`, `index`, and the rest)
//  exempts from every rule, and an identifier suffix (`guid`, `id`, `uuid`) from the content
//  rule only, because a message's GUID is not its text but a chat's GUID names the people in it.
//
//  Shared by `LogRedactionPolicyTests`, which holds log lines to it, and
//  `AuditMetadataRedactionTests`, which holds the audit record's declared fields to it: an
//  audit record is shipped to a receiver as surely as a log line is pasted into an issue, and
//  two copies of the list would drift apart.

package enum LogKeyVocabulary {

  /// A word that names a person, or a place a person is reached.
  package static let addressWords: Set<String> = [
    "address", "addresses", "handle", "handles", "chat", "chats", "participant",
    "participants", "alias", "aliases", "email", "emails", "phone", "phones", "recipient",
    "recipients", "sender", "senders", "url", "urls",
  ]

  /// A word whose value has no acceptable redacted form.
  package static let contentWords: Set<String> = [
    "text", "message", "messages", "subject", "subjects", "body", "payload", "payloads",
    "password", "token", "tokens", "secret", "secrets", "credential", "credentials",
    "arguments", "data", "content",
  ]

  /// Keys that name a PERSON's name. `name` alone is far too broad to match as a word.
  package static let nameKeys: Set<String> = [
    "name", "displayname", "contactname", "sendername", "participantname", "groupname",
    "chatname", "filename", "fullname", "firstname", "lastname", "nickname", "username",
  ]

  /// A word naming a place on disk. Refused in the helpers only; see the header.
  package static let pathWords: Set<String> = [
    "path", "paths", "file", "files", "directory", "directories", "folder", "folders",
    "home", "location", "locations",
  ]

  /// A suffix saying the value is an aggregate ABOUT the thing: `chatCount` is a number.
  package static let aggregateSuffixes: Set<String> = [
    "count", "counts", "index", "length", "size", "bytes", "duration", "ms", "seconds",
    "type", "kind", "state", "status", "code", "reason", "total", "limit", "offset",
    "version", "port", "enabled", "mode", "level", "elapsed", "attempt", "attempts",
  ]

  /// A suffix naming an identifier. Exempts from the content rule only: a message's GUID is
  /// not its text, but a chat's GUID still names the people in the chat.
  package static let identifierSuffixes: Set<String> = [
    "guid", "guids", "id", "ids", "uuid", "uuids", "rowid", "rowids", "identifier",
    "identifiers",
  ]

  package static func namesAnAddress(_ key: String) -> Bool {
    let words = Self.words(of: key)
    guard let last = words.last, !Self.aggregateSuffixes.contains(last) else { return false }
    return words.contains { Self.addressWords.contains($0) }
  }

  package static func namesContent(_ key: String) -> Bool {
    let words = Self.words(of: key)
    if Self.nameKeys.contains(words.joined()) { return true }
    guard let last = words.last else { return false }
    if Self.aggregateSuffixes.contains(last) || Self.identifierSuffixes.contains(last) {
      return false
    }
    return words.contains { Self.contentWords.contains($0) }
  }

  package static func namesAPath(_ key: String) -> Bool {
    let words = Self.words(of: key)
    guard let last = words.last, !Self.aggregateSuffixes.contains(last) else { return false }
    return words.contains { Self.pathWords.contains($0) }
  }

  /// Splits `fromAddress`, `chatGUID` and `chat_guid` alike into lowercased words.
  package static func words(of key: String) -> [String] {
    var words: [String] = []
    var current = ""
    let characters = Array(key)
    for (offset, character) in characters.enumerated() {
      guard character.isLetter || character.isNumber else {
        if !current.isEmpty { words.append(current.lowercased()) }
        current = ""
        continue
      }
      let nextIsLower = offset + 1 < characters.count && characters[offset + 1].isLowercase
      let previousIsLower = offset > 0 && characters[offset - 1].isLowercase
      // A boundary is a lower-to-upper step, or the last capital of an acronym run.
      if character.isUppercase, !current.isEmpty, previousIsLower || nextIsLower {
        words.append(current.lowercased())
        current = ""
      }
      current.append(character)
    }
    if !current.isEmpty { words.append(current.lowercased()) }
    return words
  }
}
