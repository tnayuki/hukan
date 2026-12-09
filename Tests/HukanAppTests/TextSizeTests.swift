import AppKit
import XCTest

@testable import Hukan

/// The zoom keys on the two monospace surfaces: a source tab and a terminal each change one size
/// for every tab of their kind, the two apart, and neither makes a buffer read as edited.
final class TextSizeTests: XCTestCase {
  private var root: URL!

  override func setUpWithError() throws {
    Git.initialize()
    let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("hukan-textsize-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    root = tmp.resolvingSymlinksInPath()
    for kind in TextSizes.Kind.allCases { TextSizes.shared.reset(kind) }
  }

  override func tearDownWithError() throws {
    for kind in TextSizes.Kind.allCases { TextSizes.shared.reset(kind) }
    try? FileManager.default.removeItem(at: root)
  }

  private func spin(seconds: TimeInterval = 15, until condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
      if condition() { return true }
      RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
    return condition()
  }

  /// The ladder: one rung a press, the ends hold, and ⌘0 is the standard itself.
  func testTheSizeWalksItsLadderAndResetsToTheStandard() {
    let sizes = TextSizes(defaults: nil)
    XCTAssertEqual(sizes.size(.editor), 12)
    XCTAssertEqual(sizes.size(.terminal), NSFont.systemFontSize)

    sizes.step(.editor, by: 1)
    XCTAssertEqual(sizes.size(.editor), 13)
    XCTAssertEqual(sizes.size(.terminal), NSFont.systemFontSize, "the terminal's is its own")

    sizes.step(.editor, by: 100)
    XCTAssertEqual(sizes.size(.editor), TextSizes.ladder.last, "the top holds")
    sizes.step(.editor, by: -100)
    XCTAssertEqual(sizes.size(.editor), TextSizes.ladder.first, "and the bottom")

    sizes.reset(.editor)
    XCTAssertEqual(sizes.size(.editor), 12)
  }

  /// A source tab takes the keys, and every buffer of the kind follows — without one of them
  /// reading as an unsaved edit, which is what a font attribute landing in the storage could do.
  @MainActor
  func testTheZoomKeysSizeEverySourceTabAndDirtyNone() throws {
    try "let a = 1\n".write(
      to: root.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
    try "b\n".write(to: root.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
    let workspace = Workspace()
    let worktree = workspace.addWorktree(root)
    let files = FileColumns()
    files.workspace = workspace
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
      styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    addTeardownBlock { window.close() }
    window.contentView = files.desk.view
    files.desk.reload(deskID: deskSession(in: worktree, of: workspace).id)
    files.desk.openFile(worktree: worktree, path: "b.txt", preview: false)
    let behind = try XCTUnwrap(files.desk.activeFileContent)
    files.desk.openFile(worktree: worktree, path: "a.swift", preview: false)
    let front = try XCTUnwrap(files.desk.activeFileContent)
    XCTAssertTrue(spin(until: { front.sourceFontSize != nil && behind.sourceFontSize != nil }))
    XCTAssertEqual(front.sourceFontSize, 12)

    XCTAssertTrue(files.canZoom, "a source tab has a size to change")
    files.zoom(by: 2)
    XCTAssertEqual(front.sourceFontSize, 14)
    XCTAssertEqual(behind.sourceFontSize, 14, "the tab behind it too: one size per kind")
    XCTAssertFalse(front.hasUnsavedEdit, "a size is not an edit")
    XCTAssertFalse(behind.hasUnsavedEdit)
    XCTAssertEqual(TextSizes.shared.size(.terminal), NSFont.systemFontSize)

    files.resetZoom()
    XCTAssertEqual(front.sourceFontSize, 12)
  }

  /// A terminal tab takes the keys too, and its grid is recomputed from the new cell size — the
  /// part a font swap alone would not prove.
  @MainActor
  func testTheZoomKeysSizeTheTerminal() {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory()).standardizedFileURL
    let repository = Repository(id: directory.path)
    let worktree = Worktree(url: directory, branch: "main", repository: repository)
    repository.worktrees = [worktree]
    let workspace = Workspace()
    workspace.repositories = [repository]
    workspace.selectedWorktreeID = worktree.id
    deskSession(in: worktree, of: workspace)

    let controller = WorkspaceWindowController(workspace: workspace)
    let window = controller.window
    addTeardownBlock { window?.close() }
    controller.newTerminal(nil)
    guard let terminal = workspace.terminals.first else { return XCTFail("no terminal") }
    let view = terminal.view
    defer { terminal.terminate() }
    XCTAssertTrue(spin(until: { view.getTerminal().cols > 0 && view.frame.width > 0 }))
    XCTAssertEqual(view.font.pointSize, NSFont.systemFontSize)
    let cols = view.getTerminal().cols
    // A full-screen program's mode, set the way vim sets it. SwiftTerm's own font path ends in a
    // soft reset that clears it, and the arrow keys then send what the program is not reading.
    // Fed and checked within one turn of the run loop, so the shell's own line editor cannot
    // toggle it in between.
    view.feed(text: "\u{1b}[?1h")
    XCTAssertTrue(view.getTerminal().applicationCursor)

    controller.zoomIn(nil)
    controller.zoomIn(nil)
    XCTAssertEqual(view.font.pointSize, 16)
    XCTAssertLessThan(view.getTerminal().cols, cols, "bigger cells, fewer columns")
    XCTAssertTrue(view.getTerminal().applicationCursor, "a zoom is not a reset")
    XCTAssertEqual(TextSizes.shared.size(.editor), 12, "the editor's is its own")

    controller.actualSize(nil)
    XCTAssertEqual(view.font.pointSize, NSFont.systemFontSize)
  }

  /// A note standing in for a file that is not text is not a buffer, and keeps the standard size
  /// while the buffers around it grow.
  @MainActor
  func testANoteForAFileThatIsNotTextKeepsItsSize() throws {
    try Data([0xff, 0xfe, 0x00, 0x01, 0x80]).write(to: root.appendingPathComponent("blob.bin"))
    let workspace = Workspace()
    let worktree = workspace.addWorktree(root)
    let files = FileColumns()
    files.workspace = workspace
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
      styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    addTeardownBlock { window.close() }
    window.contentView = files.desk.view
    files.desk.reload(deskID: deskSession(in: worktree, of: workspace).id)
    files.desk.openFile(worktree: worktree, path: "blob.bin", preview: false)
    let note = try XCTUnwrap(files.desk.activeFileContent)
    XCTAssertTrue(spin(until: { note.sourceFontSize != nil }))
    XCTAssertFalse(note.isShowingSource, "a note, not a buffer")
    XCTAssertFalse(files.canZoom, "nothing here for the keys to size")

    TextSizes.shared.step(.editor, by: 2)
    XCTAssertEqual(note.sourceFontSize, 12, "the zoom from another tab does not reach it")
  }

  private func textView(in view: NSView) -> NSTextView? {
    if let text = view as? NSTextView { return text }
    for subview in view.subviews { if let found = textView(in: subview) { return found } }
    return nil
  }

  /// An undo puts characters back with the attributes they were taken out with, the font
  /// included — so text replaced before a zoom came back at the old size inside a buffer at the
  /// new one. What lands is drawn at the editor's size, and fixing it is no step of its own.
  @MainActor
  func testAnUndoAfterAZoomKeepsOneSize() throws {
    try "alpha beta gamma\n".write(
      to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
    let workspace = Workspace()
    let worktree = workspace.addWorktree(root)
    let files = FileColumns()
    files.workspace = workspace
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
      styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    addTeardownBlock { window.close() }
    window.contentView = files.desk.view
    files.desk.reload(deskID: deskSession(in: worktree, of: workspace).id)
    files.desk.openFile(worktree: worktree, path: "a.txt", preview: false)
    let content = try XCTUnwrap(files.desk.activeFileContent)
    let editor = try XCTUnwrap(textView(in: content.view))
    XCTAssertTrue(spin(until: { editor.isEditable }), "the file's text landed")
    let undo = try XCTUnwrap(editor.undoManager)
    undo.groupsByEvent = false

    undo.beginUndoGrouping()
    let beta = NSRange(location: 6, length: 4)
    editor.setSelectedRange(beta)
    editor.insertText("BETA", replacementRange: beta)
    undo.endUndoGrouping()
    XCTAssertEqual(editor.string, "alpha BETA gamma\n")

    files.zoom(by: 3)
    let size = TextSizes.shared.size(.editor)
    XCTAssertGreaterThan(size, 12)

    undo.undo()
    XCTAssertEqual(editor.string, "alpha beta gamma\n", "the replacement came back out")
    var sizes = Set<CGFloat>()
    let storage = try XCTUnwrap(editor.textStorage)
    storage.enumerateAttribute(.font, in: NSRange(location: 0, length: storage.length)) {
      value, _, _ in sizes.insert((value as? NSFont)?.pointSize ?? 0)
    }
    XCTAssertEqual(sizes, [size], "one size across the buffer")
    XCTAssertFalse(undo.canUndo, "and the fix is no undo step of its own")
    XCTAssertFalse(content.hasUnsavedEdit, "back to the file")
  }

  /// A file open as text that turns into bytes on disk reloads as the note, and the note keeps
  /// the standard size even with the editor zoomed — the buffer landing has to know it is a note
  /// before it lands, or the refit meant for text reaches it.
  @MainActor
  func testATextFileTurnedBinaryUnderAZoomReloadsAsAStandardNote() throws {
    let url = root.appendingPathComponent("a.txt")
    try "alpha\n".write(to: url, atomically: true, encoding: .utf8)
    let workspace = Workspace()
    let worktree = workspace.addWorktree(root)
    let files = FileColumns()
    files.workspace = workspace
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
      styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    addTeardownBlock { window.close() }
    window.contentView = files.desk.view
    files.desk.reload(deskID: deskSession(in: worktree, of: workspace).id)
    files.desk.openFile(worktree: worktree, path: "a.txt", preview: false)
    let content = try XCTUnwrap(files.desk.activeFileContent)
    XCTAssertTrue(spin(until: { content.isShowingSource }), "the text landed")
    files.zoom(by: 3)
    XCTAssertEqual(content.sourceFontSize, TextSizes.shared.size(.editor))

    try Data([0xff, 0xfe, 0x00, 0x01, 0x80]).write(to: url)
    content.refreshCurrent()
    XCTAssertTrue(spin(until: { !content.isShowingSource }), "the note replaced the text")
    XCTAssertEqual(content.sourceFontSize, 12, "the note stays at the standard size")
  }
}
