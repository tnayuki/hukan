import XCTest

@testable import Hukan

/// A repository is open in one window at most: every route in goes to the window that already
/// holds it (`WorkspaceWindowController.holding`), and a restored state that had it in two keeps
/// it in the first.
final class OneWindowPerRepositoryTests: XCTestCase {
  private var root: URL!

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("hukan-one-window-\(UUID().uuidString)")
      .resolvingSymlinksInPath()
    try FileManager.default.createDirectory(
      at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
    try "hello\n".write(
      to: root.appendingPathComponent("src/a.txt"), atomically: true, encoding: .utf8)
    let git = Process()
    git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    git.arguments = ["init", "-q", "-b", "main"]
    git.currentDirectoryURL = root
    try git.run()
    git.waitUntilExit()
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: root)
  }

  private func gitInit(_ directory: URL) throws {
    let git = Process()
    git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    git.arguments = ["init", "-q", "-b", "main"]
    git.currentDirectoryURL = directory
    try git.run()
    git.waitUntilExit()
  }

  private func window() throws -> (WorkspaceWindowController, NSWindow) {
    let controller = WorkspaceWindowController(workspace: Workspace())
    return (controller, try XCTUnwrap(controller.window))
  }

  func testAPathOpenedInAnotherWindowGoesToTheWindowHoldingIt() throws {
    let (first, firstWindow) = try window()
    defer { firstWindow.close() }
    let (second, secondWindow) = try window()
    defer { secondWindow.close() }

    XCTAssertNotNil(first.openPath(root))
    XCTAssertEqual(first.workspace.repositories.count, 1)

    // The repository itself, a directory inside it, and a file of it: none opens it again.
    XCTAssertNotNil(second.openPath(root))
    XCTAssertNotNil(second.openPath(root.appendingPathComponent("src")))
    // A file opens on a session's desk and there is none here, so only where it went is asked.
    _ = second.openPath(root.appendingPathComponent("src/a.txt"))
    XCTAssertTrue(second.workspace.repositories.isEmpty)
    XCTAssertEqual(first.workspace.repositories.count, 1)
    XCTAssertTrue(WorkspaceWindowController.holding(root) === first)
  }

  func testARestoredStateWithTheRepositoryInTwoWindowsKeepsItInTheFirst() throws {
    let (first, firstWindow) = try window()
    defer { firstWindow.close() }
    XCTAssertNotNil(first.openPath(root))

    let archiver = NSKeyedArchiver(requiringSecureCoding: true)
    first.workspace.encodeState(to: archiver)
    archiver.finishEncoding()
    let (second, secondWindow) = try window()
    defer { secondWindow.close() }
    second.window(
      secondWindow,
      didDecodeRestorableState: try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData))

    XCTAssertTrue(second.workspace.repositories.isEmpty)
    XCTAssertEqual(first.workspace.repositories.count, 1)
  }

  /// A repository nested inside another's directory is found in its own window, not in the one
  /// whose checkout encloses it; and a symlink names the directory it points at.
  func testTheRepositorysOwnWindowWinsAndASymlinkIsFollowed() throws {
    let nested = root.appendingPathComponent("src/nested")
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    try gitInit(nested)
    let link = root.deletingLastPathComponent().appendingPathComponent(
      "hukan-one-window-link-\(UUID().uuidString)")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
    defer { try? FileManager.default.removeItem(at: link) }

    let (inner, innerWindow) = try window()
    defer { innerWindow.close() }
    let (outer, outerWindow) = try window()
    defer { outerWindow.close() }
    XCTAssertNotNil(inner.openPath(nested))
    XCTAssertNotNil(outer.openPath(root))

    XCTAssertTrue(WorkspaceWindowController.holding(nested) === inner)
    XCTAssertTrue(WorkspaceWindowController.holding(link) === outer)
  }

  /// Two plain directories, one inside the other, open in two windows: a path under the inner one
  /// has no git identity to match, so it goes to the window with the deeper checkout.
  func testWithoutGitTheDeepestCheckoutWins() throws {
    let outerDirectory = FileManager.default.temporaryDirectory
      .appendingPathComponent("hukan-plain-\(UUID().uuidString)").resolvingSymlinksInPath()
    let innerDirectory = outerDirectory.appendingPathComponent("inner")
    try FileManager.default.createDirectory(at: innerDirectory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: outerDirectory) }
    let (outer, outerWindow) = try window()
    defer { outerWindow.close() }
    let (inner, innerWindow) = try window()
    defer { innerWindow.close() }
    outer.workspace.openRepository(outerDirectory)
    inner.workspace.openRepository(innerDirectory)

    XCTAssertTrue(
      WorkspaceWindowController.holding(innerDirectory.appendingPathComponent("a.txt")) === inner)
    XCTAssertTrue(
      WorkspaceWindowController.holding(outerDirectory.appendingPathComponent("b.txt")) === outer)
  }
}
