//  AmericanSpellingPolicyTests
//  American spelling in everything we write, and the stored values that keep the old one.
//
//  Prose and every identifier we own are American English. The rule was once British and the
//  tree mostly American, because nothing held it; a rule this cheap to break and this tedious
//  to review is held by a scan or not at all. So this suite reads the code, the tools, the
//  packaging, the workflows and the documentation, whole files with comments and strings,
//  and fails on a British spelling, naming the American one.
//
//  A LIST, not a suffix rule: `-ise` is correct in promise, exercise and otherwise. The list
//  is built from stems and the endings each takes, so a form nobody has written yet is caught.
//  Words are read inside identifiers too, split at case and underscore boundaries, so a
//  camelCase or SCREAMING_CASE name is judged part by part.
//
//  What keeps its spelling is a stored or sent value and Apple's own names: a column, a
//  released migration, a stored raw value, a stable diagnostic code, an Apple selector. Each
//  is an allowlist entry, matched as the literal text around the word, with its reason; an
//  entry that matches nothing fails, so the list cannot outlive what it names.
//
//  Cheap on purpose: one pass over each file's bytes, no regular expression, the files in
//  slices across the cores. A word part's hash is built as it is read, and only a hash the
//  list could produce (a bit set of 65,536 entries) builds a `String` for the exact lookup.

import BBTestCore
import Foundation
import Testing

@Suite("American spelling")
struct AmericanSpellingPolicyTests {

  static let rule = PolicyRule(
    rule: "Prose and every identifier we own are spelled in American English.",
    fix: "Use the American spelling each line names. A stored or wire value keeps its spelling: "
      + "rename the Swift name around it, and allowlist the value here with the reason.",
    home: #"docs/NAMING.md, "Spelling""#)

  // MARK: - What keeps its spelling

  /// Literal text that may hold a British spelling, each with the reason. A hit is allowed
  /// when one of these covers it.
  static let allowed: [String: String] = [
    "offence_count": "the `blocked_client` column and the audit record's field, both stored",
    "addBlockOffenceCount": "a released migration's identifier, stored in grdb_migrations",
    "normaliseTimestampColumnNames": "a released migration's identifier, stored in grdb_migrations",
    #"= "cancelled""#: "`ScheduledMessageStatus.canceled`'s raw value, the stored `status`",
    #"status: "cancelled")"#: "a legacy server's stored scheduled message status, as it wrote it",
    #"["sent", "cancelled"]"#: "the same legacy status, read back unchanged",
    "export.unrecognised_sections": "a diagnostic code, documented as stable across releases",
    "Task.isCancelled": "Apple's name",
    #"Task\.isCancelled"#: "Apple's name, in a pattern that looks for it",
    "case .cancelled: return CancellationError()": "Apple's `URLError.Code.cancelled`",
    "case .creationCancelled": "Apple's `ImageCreator.Error.creationCancelled`",
    "_MSMessageCustomAcknowledgement": "an Apple class, looked up by name",
    "customAcknowledgementMessageWithPayloadData": "an Apple selector, looked up by name",
    "balloonViewDidRequestSendCustomAcknowledgementPayload": "an Apple selector",
  ]

  // MARK: - The check

  @Test("No British spelling in the code, the tools or the documentation")
  func noBritishSpelling() async throws {
    let files = try Corpus.files()
    // In slices across the cores: the scan is the suite's whole cost, and files share nothing.
    let width = max(1, files.count / 16)
    let found = await withTaskGroup(of: Findings.self) { group in
      for first in stride(from: 0, to: files.count, by: width) {
        let slice = Array(files[first..<min(first + width, files.count)])
        group.addTask { Self.findings(in: slice) }
      }
      return await group.reduce(into: Findings()) { $0.merge($1) }
    }
    #expect(found.offenders.isEmpty, Self.rule.comment(found.offenders.sorted()))
    for (entry, reason) in Self.allowed.sorted(by: { $0.key < $1.key })
    where !found.used.contains(entry) {
      Issue.record("\(entry) is allowed (\(reason)) but no longer matches; remove it")
    }
  }

  /// What a scan of some files found: the lines that break the rule, and the allowlist
  /// entries that admitted at least one hit.
  struct Findings: Sendable {
    var offenders: [String] = []
    var used: Set<String> = []

    mutating func merge(_ other: Findings) {
      offenders += other.offenders
      used.formUnion(other.used)
    }
  }

  static func findings(in files: [SourceFile]) -> Findings {
    var found = Findings()
    for file in files {
      for hit in hits(in: file.path) {
        found.offenders.append("\(file.path): file name: \(hit.british) -> \(hit.american)")
      }
      for hit in hits(in: file.text) {
        if let entry = allowance(covering: hit, in: file.text) {
          found.used.insert(entry)
          continue
        }
        let line = line(of: hit.start, in: file.text)
        found.offenders.append(
          "\(file.path):\(line.number): \(hit.british) -> \(hit.american): \(line.text)")
      }
    }
    return found
  }

  /// Guards the guard: a list that stopped recognizing anything would pass silently, and one
  /// that took the words that only look British would be switched off.
  @Test("The list catches British spellings, inside identifiers too, and spares the rest")
  func detectorWorks() {
    func american(_ text: String) -> [String] { Self.hits(in: text).map(\.american) }
    #expect(american("normaliseKey") == ["normalize"])
    #expect(american("SettingsCatalogue") == ["Catalog"])
    #expect(american("START_MINIMISED") == ["MINIMIZED"])
    #expect(american("URLNormaliser") == ["Normalizer"])
    #expect(american("COLOURSettings") == ["COLOR"])
    #expect(american("the behaviour was cancelled") == ["behavior", "canceled"])
    #expect(american("a licence, a colour, a centre") == ["license", "color", "center"])
    #expect(american("whilst greyed out, amongst others") == ["while", "grayed", "among"])
    #expect(
      american("unrecognised, initialisers, analysed") == [
        "unrecognized", "initializers", "analyzed",
      ])
    let spared = """
      promise exercise otherwise precise enterprise premise expertise concise advise revise \
      surprise compromise franchise raise noise wise rise paradise disguise advertise \
      supervise analyses emphasis synthesis parentheses cancellation enrolled labeled canceled
      """
    #expect(american(spared).isEmpty)
  }

  /// Guards the reach: the check passes identically whether a root is in the corpus or
  /// silently absent, so the corpus is asserted to contain what it is meant to cover.
  @Test("The scan reads the code, the tools and the documentation")
  func corpusCoversTheTree() throws {
    let paths = try Corpus.files().map(\.path)
    for prefix in ["Sources/", "Tests/", "Helper/", "Tools/", "Packaging/", "docs/", ".claude/"] {
      #expect(paths.contains { $0.hasPrefix(prefix) }, "\(prefix) is not being scanned")
    }
    #expect(paths.contains("CLAUDE.md"), "top-level markdown is not being scanned")
    #expect(paths.contains { $0.hasSuffix(".sh") }, "shell scripts are not being scanned")
    #expect(!paths.contains { $0.hasPrefix("docs/headers/") }, "Apple's headers were scanned")
    #expect(!paths.contains { $0.contains("Fixtures/") }, "a recorded fixture was scanned")
    #expect(!paths.contains { $0.hasSuffix(".local.md") }, "a *.local.md reached the scan")
  }

  // MARK: - Reading a text

  struct Hit: Equatable {
    /// Byte offsets of the word part in the UTF-8 text.
    let start: Int
    let end: Int
    let british: String
    let american: String
  }

  /// Every British word part in `text`, in order.
  ///
  /// One pass over the bytes. A part is a run of letters split at case boundaries the way an
  /// identifier is read: URLNormaliser is URL and Normaliser, normaliseKey is
  /// normalise and Key. Each part's lowercase FNV-1a hash is built as it is read, and only
  /// a part whose hash bit is set builds a `String` for the exact lookup.
  static func hits(in text: String) -> [Hit] {
    var text = text
    return text.withUTF8 { buffer in
      guard let bytes = buffer.baseAddress else { return [] }
      var found: [Hit] = []
      // Plain locals and no nested function: this loop runs once per byte of the tree in a
      // debug build, where a variable captured by a closure is checked on every access and a
      // static read is a call.
      let filter = Words.filter
      let offset = Words.offset
      let prime: UInt64 = 0x0000_0100_0000_01B3
      let count = buffer.count
      var index = 0
      var start = 0
      var hash: UInt64 = 0
      /// `hash` before its last byte, for a part that ends one byte back.
      var previous: UInt64 = 0
      /// 0 none, 1 lowercase run, 2+ an uppercase run of that length minus one.
      var state = 0
      /// Where the part that just ended stops, or -1.
      var ended = -1

      while index <= count {
        let byte: UInt8 = index < count ? bytes[index] : 0
        var next = state
        if byte &- 97 < 26 {
          if state >= 3 {
            // `URLNormaliser`: the last capital of a run starts the next part.
            ended = index - 1
          }
          next = 1
        } else if byte &- 65 < 26 {
          if state == 1 { ended = index }
          next = state == 1 || state == 0 ? 2 : state + 1
        } else {
          if state != 0 { ended = index }
          next = 0
        }
        if ended >= 0 {
          let ending = ended == index ? hash : previous
          let bit = Int(truncatingIfNeeded: ending & 0xFFFF)
          if filter[bit >> 6] & (1 << UInt64(bit & 63)) != 0,
            let hit = judge(bytes, from: start, to: ended)
          {
            found.append(hit)
          }
          if state >= 3 && next == 1 {
            start = index - 1
            hash = (offset ^ UInt64(bytes[index - 1] | 0x20)) &* prime
          } else {
            start = index
            hash = offset
          }
          ended = -1
        } else if state == 0 {
          start = index
          hash = offset
        }
        if next != 0 {
          previous = hash
          hash = (hash ^ UInt64(byte | 0x20)) &* prime
        }
        state = next
        index += 1
      }
      return found
    }
  }

  /// The part `bytes[start..<end]` as a hit, when it is a listed British spelling.
  private static func judge(_ bytes: UnsafePointer<UInt8>, from start: Int, to end: Int) -> Hit? {
    let length = end - start
    guard length >= Words.shortest, length <= Words.longest else { return nil }
    let part = String(
      decoding: UnsafeBufferPointer(start: bytes + start, count: length), as: UTF8.self)
    guard let american = Words.american[part.lowercased()] else { return nil }
    return Hit(start: start, end: end, british: part, american: Words.matchingCase(american, part))
  }

  /// The allowlist entry whose text covers `hit`, if any.
  static func allowance(covering hit: Hit, in text: String) -> String? {
    let bytes = Array(text.utf8)
    for entry in allowed.keys {
      let wanted = Array(entry.utf8)
      let low = max(0, hit.end - wanted.count)
      let high = min(bytes.count - wanted.count, hit.start)
      guard low <= high else { continue }
      for origin in low...high where bytes[origin..<origin + wanted.count].elementsEqual(wanted) {
        return entry
      }
    }
    return nil
  }

  /// The one-based line holding byte `offset`, and its text.
  static func line(of offset: Int, in text: String) -> (number: Int, text: String) {
    let bytes = Array(text.utf8)
    let newline = UInt8(ascii: "\n")
    let number = bytes[..<offset].reduce(1) { $1 == newline ? $0 + 1 : $0 }
    let first = bytes[..<offset].lastIndex(of: newline).map { $0 + 1 } ?? 0
    let last = bytes[offset...].firstIndex(of: newline) ?? bytes.count
    let line = String(decoding: bytes[first..<last], as: UTF8.self)
    return (number, line.trimmingCharacters(in: .whitespaces))
  }
}

// MARK: - The word list

/// British spellings and their American forms, built from stems and the suffixes each takes.
enum Words {

  /// `-our` stems, and the endings each is written with.
  private static let our: [String: [String]] = [
    "behaviour": ["", "s", "al", "ally"],
    "colour": ["", "s", "ed", "ing", "ful", "less", "ise", "ised", "ises", "ising"],
    "favour": ["", "s", "ed", "ing", "able", "ably", "ite", "ites"],
    "honour": ["", "s", "ed", "ing", "able"],
    "flavour": ["", "s", "ed", "ing"],
    "labour": ["", "s", "ed", "ing"],
    "neighbour": ["", "s", "ing", "hood"],
    "humour": ["", "s"],
    "rumour": ["", "s", "ed"],
    "harbour": ["", "s", "ed", "ing"],
    "armour": ["", "ed"],
    "vapour": ["", "s"],
    "odour": ["", "s"],
    "endeavour": ["", "s", "ed", "ing"],
    "savour": ["", "s", "ed", "ing"],
    "rigour": [""],
    "vigour": [""],
    "clamour": ["", "s", "ed", "ing"],
    "candour": [""],
    "fervour": [""],
    "saviour": ["", "s"],
    "splendour": [""],
    "valour": [""],
    "parlour": ["", "s"],
    "tumour": ["", "s"],
  ]

  /// `-re` words that are `-er` in American English.
  private static let re = [
    "centre", "metre", "litre", "theatre", "fibre", "calibre", "spectre", "lustre", "sabre",
    "meagre", "sombre", "kilometre", "millimetre", "centimetre",
  ]

  /// `-ence` nouns that are `-ense`.
  private static let ence = ["licence", "defence", "offence", "pretence"]

  /// Stems whose final `l` is doubled before a suffix in British English only.
  private static let doubledL = [
    "cancel", "label", "model", "travel", "signal", "dial", "tunnel", "level", "fuel",
    "channel", "marshal", "total", "counsel", "equal", "rival", "quarrel", "panel", "pencil",
    "shovel", "funnel", "unravel", "bevel", "duel", "grovel", "libel", "marvel", "pummel",
    "swivel", "yodel", "credential", "mislabel", "relabel", "unlabel", "remodel", "unmodel",
    "initial", "jewel", "kernel", "snorkel", "spiral", "trial", "refuel", "enamel", "gravel",
  ]

  /// Roots that take `-ise`, `-ised`, `-isation` and the rest. Roots only: the words that
  /// end in `-ise` in both spellings (promise, exercise, otherwise) are not on it.
  private static let iseRoots = """
    alphabet amort anonym apolog atom author canonical capital categor central character civil
    colon commercial container critic crystall custom daemon demon depriorit desynchron
    destabil digit econom emphas energ equal external fertil final formal general global
    harmon hospital human hypothes ideal immun individual initial internal international
    italic item jeopard legal legitim lexical local magnet marginal material maxim memo memor
    metabol minim mobil modern monet moral natural neutral normal optim organ oxid parallel
    parameter parenthes patron penal personal plural polar popular prioriti privat pseudonym
    public quant random raster rational real recogn regional regular reorgan revolution sanit
    scrutin sensit serial social special stabil standard steril subsid summar symbol sympath
    synchron synthes system terror theor token tranquil trivial union urban util vandal vapor
    vector verbal victim virtual visual vocal western deserial reinitial unrecogn unauthor
    uncategor uninitial unsanit unorgan unnormal renormal resynchron reserial decentral
    """.split(whereSeparator: \.isWhitespace).map(String.init)

  private static let iseEndings: [(String, String)] = [
    ("ise", "ize"), ("ised", "ized"), ("ises", "izes"), ("ising", "izing"),
    ("isation", "ization"), ("isations", "izations"), ("iser", "izer"), ("isers", "izers"),
    ("isable", "izable"), ("isational", "izational"),
  ]

  /// Everything a rule above does not produce.
  private static let words: [String: String] = [
    "whilst": "while", "amongst": "among", "grey": "gray", "greys": "grays", "greyed": "grayed",
    "greying": "graying", "greyish": "grayish", "greyscale": "grayscale",
    "judgement": "judgment", "judgements": "judgments", "acknowledgement": "acknowledgment",
    "acknowledgements": "acknowledgments", "programme": "program", "programmes": "programs",
    "artefact": "artifact", "artefacts": "artifacts", "ageing": "aging",
    "sceptical": "skeptical", "sceptic": "skeptic", "scepticism": "skepticism",
    "aluminium": "aluminum", "cheque": "check", "cheques": "checks", "maths": "math",
    "learnt": "learned", "spelt": "spelled", "dreamt": "dreamed", "spoilt": "spoiled",
    "aeroplane": "airplane", "aeroplanes": "airplanes", "sulphur": "sulfur", "cosy": "cozy",
    "pyjamas": "pajamas", "moustache": "mustache", "plough": "plow", "tyre": "tire",
    "tyres": "tires", "storey": "story", "storeys": "stories", "kerb": "curb",
    "draught": "draft", "draughts": "drafts", "mould": "mold", "moulds": "molds",
    "mouldy": "moldy", "smoulder": "smolder", "practise": "practice", "practised": "practiced",
    "practises": "practices", "practising": "practicing", "fortnight": "two weeks",
    "fortnightly": "biweekly", "analyse": "analyze", "analysed": "analyzed",
    "analysing": "analyzing", "analyser": "analyzer", "analysers": "analyzers",
    "paralyse": "paralyze", "paralysed": "paralyzed", "paralysing": "paralyzing",
    "catalyse": "catalyze", "catalysed": "catalyzed", "orientated": "oriented",
    "orientate": "orient", "orientating": "orienting", "connexion": "connection",
    "speciality": "specialty", "specialities": "specialties",
    "encyclopaedia": "encyclopedia", "paediatric": "pediatric", "oesophagus": "esophagus",
    "haemorrhage": "hemorrhage", "mediaeval": "medieval", "omelette": "omelet",
    "catalogue": "catalog", "catalogues": "catalogs", "catalogued": "cataloged",
    "cataloguing": "cataloging", "analogue": "analog", "analogues": "analogs",
    "dialogue": "dialog", "dialogues": "dialogs", "centred": "centered",
    "centring": "centering", "recentre": "recenter", "recentred": "recentered",
    "manoeuvre": "maneuver", "manoeuvres": "maneuvers", "manoeuvred": "maneuvered",
    "manoeuvring": "maneuvering", "licenced": "licensed", "unlicenced": "unlicensed",
    "defenceless": "defenseless", "uncoloured": "uncolored", "unfavourable": "unfavorable",
    "unfavourably": "unfavorably", "dishonour": "dishonor", "dishonoured": "dishonored",
    "misbehaviour": "misbehavior", "traveller": "traveler", "travellers": "travelers",
    "modeller": "modeler", "modellers": "modelers", "jewellery": "jewelry",
    "marvellous": "marvelous", "woollen": "woolen", "enrol": "enroll", "enrols": "enrolls",
    "enrolment": "enrollment", "enrolments": "enrollments", "unenrol": "unenroll",
    "fulfil": "fulfill", "fulfils": "fulfills", "fulfilment": "fulfillment",
    "instalment": "installment", "instalments": "installments", "skilful": "skillful",
    "skilfully": "skillfully", "wilful": "willful", "wilfully": "willfully",
    "instil": "instill", "instils": "instills", "distil": "distill", "distils": "distills",
    "enthral": "enthrall", "focussed": "focused", "focussing": "focusing",
    "benefitted": "benefited", "benefitting": "benefiting", "targetted": "targeted",
    "targetting": "targeting",
  ]

  /// British spelling, lowercased, to American.
  static let american: [String: String] = {
    var map = words
    for (stem, endings) in our {
      let base = String(stem.dropLast(2)) + "r"
      for ending in endings { map[stem + ending] = base + ending }
    }
    for word in re {
      let base = String(word.dropLast(2)) + "er"
      map[word] = base
      map[word + "s"] = base + "s"
    }
    for word in ence {
      let base = String(word.dropLast(2)) + "se"
      map[word] = base
      map[word + "s"] = base + "s"
    }
    let undoubledAgentNouns: Set<String> = [
      "cancel", "dial", "equal", "level", "model", "trial", "jewel", "initial",
    ]
    for stem in doubledL {
      map[stem + "led"] = stem + "ed"
      map[stem + "ling"] = stem + "ing"
      if !undoubledAgentNouns.contains(stem) {
        map[stem + "ler"] = stem + "er"
        map[stem + "lers"] = stem + "ers"
      }
    }
    for root in iseRoots {
      for (british, american) in iseEndings { map[root + british] = root + american }
    }
    return map
  }()

  static let shortest = american.keys.map(\.utf8.count).min() ?? 0
  static let longest = american.keys.map(\.utf8.count).max() ?? 0

  static let offset: UInt64 = 0xcbf2_9ce4_8422_2325

  /// One FNV-1a step over a lowercase byte.
  @inline(__always)
  static func step(_ hash: UInt64, _ byte: UInt8) -> UInt64 {
    (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3
  }

  /// A bit per low 16 bits of a listed word's hash: the test a part passes before a `String`
  /// is built for it.
  static let filter: [UInt64] = {
    var bits = [UInt64](repeating: 0, count: 1024)
    for word in american.keys {
      let hash = word.utf8.reduce(offset) { step($0, $1) }
      let bit = Int(truncatingIfNeeded: hash & 0xFFFF)
      bits[bit >> 6] |= 1 << UInt64(bit & 63)
    }
    return bits
  }()

  /// `american` in the case `british` was written in: lower, capitalized, or all capitals.
  static func matchingCase(_ american: String, _ british: String) -> String {
    if british.count > 1, british == british.uppercased() { return american.uppercased() }
    if british.first?.isUppercase == true {
      return american.prefix(1).uppercased() + american.dropFirst()
    }
    return american
  }
}

// MARK: - Reading the tree

private enum Corpus {
  static let extensions: Set<String> = [
    "swift", "md", "sh", "py", "mjs", "js", "h", "m", "c", "conf", "yml", "plist",
    "entitlements", "html", "txt", "toml",
  ]

  /// Everything a person writes here: the code, the tools, the packaging, the documentation
  /// and the workflows. Left out: Apple's headers and the database samples (Apple's words),
  /// every recorded fixture (what the reference and Messages sent), the vendored Scalar
  /// bundle, a `*.local.md` (git-ignored, so not part of the repository), and this file,
  /// which has to spell what it bans.
  static func files() throws -> [SourceFile] {
    let top = try SourceScanner.files(under: [""], extensions: ["md"], recursive: false)
    let tree = try SourceScanner.files(
      under: ["Sources", "Tests", "Helper", "Tools", "Packaging", "docs", ".claude", ".github"],
      extensions: extensions, minimum: 1500)
    return (top + tree).filter { file in
      !file.path.hasPrefix("docs/headers/") && !file.path.hasPrefix("docs/database/samples/")
        && !file.path.hasPrefix("Fixtures/") && !file.path.contains("/Fixtures/")
        && !file.path.contains("/Resources/APIDocs/scalar")
        && !file.name.hasSuffix(".local.md")
        && file.name != "AmericanSpellingPolicyTests.swift"
    }
  }
}
