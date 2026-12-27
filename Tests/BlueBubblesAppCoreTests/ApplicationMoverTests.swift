//  ApplicationMoverTests
//  Moving the app to Applications, in temporary folders.
//
//  Every case runs against a fake bundle and a fake Applications folder, with the Trash and
//  "is it running" injected, so nothing here touches `/Applications` or the user's Trash.
//  What is asserted is what a failure must not cost: the installed copy is never lost, no
//  half-copied bundle is left beside it, and the source keeps its quarantine while the copy
//  does not.

import BBCore
import BlueBubblesAppCore
import Darwin
import Foundation
import Testing

@Suite("Moving the app to Applications")
struct ApplicationMoverTests {

  @Test("A fresh move copies the bundle, unquarantined, and leaves the source alone")
  func freshMove() throws {
    let scene = try Scene()
    let mover = scene.mover()
    let plan = mover.plan(source: scene.source)
    #expect(plan.replacing == nil)
    #expect(plan.destination == scene.applications.appendingPathComponent("BlueBubbles.app"))

    let moved = try mover.move(plan)
    #expect(moved == plan.destination)
    #expect(Scene.version(of: moved) == "2.0")
    // The nested symlink survives as a link, as a framework's `Versions/Current` must.
    let link = moved.appendingPathComponent("Contents/Frameworks/Current").path
    #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: link)) == "A")
    #expect(Scene.quarantined(in: moved).isEmpty)
    #expect(!Scene.quarantined(in: scene.source).isEmpty)
    #expect(scene.leftovers().isEmpty)
  }

  @Test("A copy already there is named in the plan and goes to the Trash")
  func replaces() throws {
    let scene = try Scene(installedVersion: "1.0")
    let mover = scene.mover()
    let plan = mover.plan(source: scene.source)
    #expect(plan.replacing == .init(version: "1.0"))

    _ = try mover.move(plan)
    #expect(Scene.version(of: plan.destination) == "2.0")
    #expect(Scene.version(of: scene.trashed()) == "1.0")
    #expect(scene.leftovers().isEmpty)
  }

  @Test("A running copy is not replaced")
  func runningCopy() throws {
    let scene = try Scene(installedVersion: "1.0")
    let mover = scene.mover(isRunning: true)
    #expect(throws: ApplicationMover.MoveError.installedCopyIsRunning) {
      try mover.move(mover.plan(source: scene.source))
    }
    #expect(Scene.version(of: scene.installed) == "1.0")
    #expect(scene.leftovers().isEmpty)
  }

  @Test("A Trash that refuses leaves the installed copy and nothing beside it")
  func trashRefuses() throws {
    let scene = try Scene(installedVersion: "1.0")
    let mover = scene.mover(trashFails: true)
    #expect {
      try mover.move(mover.plan(source: scene.source))
    } throws: { error in
      guard case .couldNotReplace = error as? ApplicationMover.MoveError else { return false }
      return true
    }
    #expect(Scene.version(of: scene.installed) == "1.0")
    #expect(scene.leftovers().isEmpty)
  }

  @Test("A copy that fails leaves nothing beside the installed copy")
  func copyFails() throws {
    let scene = try Scene(installedVersion: "1.0")
    let mover = scene.mover()
    let plan = mover.plan(source: scene.source)
    try FileManager.default.removeItem(at: scene.source)
    #expect {
      try mover.move(plan)
    } throws: { error in
      guard case .copyFailed = error as? ApplicationMover.MoveError else { return false }
      return true
    }
    #expect(Scene.version(of: scene.installed) == "1.0")
    #expect(scene.leftovers().isEmpty)
  }

  @Test("Every failure has a sentence a person can act on")
  func failuresSaySomething() {
    for error: ApplicationMover.MoveError in [
      .installedCopyIsRunning, .copyFailed("x"), .couldNotReplace("x"),
    ] {
      #expect(DiagnosticText.sentence(for: error) == error.body)
      #expect(!error.body.isEmpty)
    }
  }
}

/// A fake bundle, a fake Applications folder and a fake Trash, under one temporary root that
/// goes when the scene does.
private final class Scene {
  let root: URL
  let source: URL
  let applications: URL
  let trash: URL
  var installed: URL { applications.appendingPathComponent("BlueBubbles.app") }

  init(installedVersion: String? = nil) throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("ApplicationMoverTests-\(UUID().uuidString)")
    source = root.appendingPathComponent("Image/BlueBubbles.app")
    applications = root.appendingPathComponent("Applications")
    trash = root.appendingPathComponent("Trash")
    for folder in [applications, trash] {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    try Self.makeBundle(at: source, version: "2.0", quarantined: true)
    if let installedVersion {
      try Self.makeBundle(at: installed, version: installedVersion, quarantined: false)
    }
  }

  deinit { try? FileManager.default.removeItem(at: root) }  // Cleanup only.

  func mover(isRunning: Bool = false, trashFails: Bool = false) -> ApplicationMover {
    let trash = self.trash
    return ApplicationMover(
      applications: applications,
      isRunning: { _ in isRunning },
      trash: { url in
        if trashFails { throw CocoaError(.fileWriteNoPermission) }
        let target = trash.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.moveItem(at: url, to: target)
        return target
      })
  }

  func trashed() -> URL { trash.appendingPathComponent("BlueBubbles.app") }

  /// Anything in Applications besides the installed bundle: a staged copy left behind.
  func leftovers() -> [String] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: applications.path)) ?? []
    return names.filter { $0 != "BlueBubbles.app" }
  }

  static func makeBundle(at url: URL, version: String, quarantined: Bool) throws {
    let contents = url.appendingPathComponent("Contents")
    let frameworks = contents.appendingPathComponent("Frameworks")
    try FileManager.default.createDirectory(
      at: frameworks.appendingPathComponent("A"), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
      atPath: frameworks.appendingPathComponent("Current").path, withDestinationPath: "A")
    let info: [String: Any] = [
      "CFBundleIdentifier": "com.example.mover-test", "CFBundleShortVersionString": version,
      "CFBundlePackageType": "APPL",
    ]
    let data = try PropertyListSerialization.data(
      fromPropertyList: info, format: .xml, options: 0)
    try data.write(to: contents.appendingPathComponent("Info.plist"))
    guard quarantined else { return }
    for path in [url.path, contents.appendingPathComponent("Info.plist").path] {
      let value = "0081;00000000;Test;"
      let result = value.withCString { bytes in
        setxattr(path, "com.apple.quarantine", bytes, strlen(bytes), 0, 0)
      }
      #expect(result == 0)
    }
  }

  static func version(of url: URL) -> String? {
    let info = url.appendingPathComponent("Contents/Info.plist")
    guard let data = try? Data(contentsOf: info),
      let plist = try? PropertyListSerialization.propertyList(from: data, format: nil)
        as? [String: Any]
    else { return nil }
    return plist["CFBundleShortVersionString"] as? String
  }

  /// Every path under `url`, itself included, that still carries the quarantine attribute.
  static func quarantined(in url: URL) -> [String] {
    var paths = [url.path]
    if let walk = FileManager.default.enumerator(atPath: url.path) {
      while let entry = walk.nextObject() as? String {
        paths.append(url.appendingPathComponent(entry).path)
      }
    }
    return paths.filter { getxattr($0, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) >= 0 }
  }
}
