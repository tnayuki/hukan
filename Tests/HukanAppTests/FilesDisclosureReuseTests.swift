import AppKit
import XCTest

@testable import Hukan

/// AppKit makes a disclosure triangle for every row an outline builds and never frees the old
/// one (measured on a plain `NSOutlineView`: twenty reloads of four rows left eighty alive). The
/// files tree redraws on every FSEvents batch, so the panel hands its idle triangles out again;
/// this pins that redrawing it does not keep adding to them.
final class FilesDisclosureReuseTests: XCTestCase {
  private var window: NSWindow?
  private var root: URL?

  override func tearDown() {
    window?.close()
    window = nil
    if let root { try? FileManager.default.removeItem(at: root) }
    root = nil
    super.tearDown()
  }

  private final class Box { weak var view: NSView? }

  private func disclosureButtons(_ outline: NSOutlineView) -> [NSView] {
    (0..<outline.numberOfRows).flatMap { row -> [NSView] in
      guard let rowView = outline.rowView(atRow: row, makeIfNecessary: false) else { return [] }
      return rowView.subviews.filter { $0.identifier == NSOutlineView.disclosureButtonIdentifier }
    }
  }

  @MainActor
  func testRedrawingTheTreeDoesNotPileUpDisclosureTriangles() throws {
    let root = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("hukan-disclosure-\(UUID().uuidString)")
    self.root = root
    let files = ["a/x.swift", "b/y.swift", "c/z.swift", "d/e/w.swift"]
    for path in files {
      let file = root.appendingPathComponent(path)
      try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try "x\n".write(to: file, atomically: true, encoding: .utf8)
    }
    let repository = Repository(id: root.path)
    let worktree = Worktree(url: root, repository: repository)
    worktree.trackedFiles = files
    worktree.hasLoadedFiles = true
    repository.worktrees = [worktree]

    let panel = FilesPanelViewController()
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 260, height: 600), styleMask: [.titled],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    self.window = window
    window.contentView = panel.view
    window.orderFront(nil)
    window.displayIfNeeded()
    panel.show(worktree: worktree)
    func find(_ view: NSView) -> NSOutlineView? {
      (view as? NSOutlineView) ?? view.subviews.lazy.compactMap(find).first
    }
    let outline = try XCTUnwrap(find(panel.view))
    outline.expandItem(outline.item(atRow: 0))
    window.displayIfNeeded()

    var boxes: [Box] = []
    func redraw(times: Int) -> Int {
      for _ in 0..<times {
        autoreleasepool {
          for button in disclosureButtons(outline) {
            let box = Box()
            box.view = button
            boxes.append(box)
          }
          panel.pathsMoved(nil)
          window.displayIfNeeded()
        }
      }
      return Set(boxes.compactMap { $0.view.map(ObjectIdentifier.init) }).count
    }
    let early = redraw(times: 5)
    let late = redraw(times: 45)
    XCTAssertGreaterThan(early, 0, "the folders have triangles to watch")
    XCTAssertEqual(late, early, "forty-five more redraws made no new triangle")

    // A triangle handed out again still says which way its own row is folded.
    var open = 0
    for row in 0..<outline.numberOfRows {
      guard let rowView = outline.rowView(atRow: row, makeIfNecessary: false),
        let button = rowView.subviews.first(where: {
          $0.identifier == NSOutlineView.disclosureButtonIdentifier
        }) as? NSButton
      else { continue }
      XCTAssertEqual(button.state == .on, outline.isItemExpanded(outline.item(atRow: row)))
      if button.state == .on { open += 1 }
    }
    XCTAssertEqual(open, 1, "only the opened folder shows open")
  }
}
