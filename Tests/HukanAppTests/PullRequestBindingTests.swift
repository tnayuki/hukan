import AppKit
import XCTest

@testable import Hukan

/// The desktop app's `ccd_pr` server, three of its tools hosted as a local record: which URLs are
/// taken as pull requests, which hosts as GitHub's, which remotes as the checkout's repository, and
/// what a binding does to the session's row and notes.
final class PullRequestBindingTests: XCTestCase {
  private var root: URL!
  private var controller: WorkspaceWindowController?

  override func setUpWithError() throws {
    Git.initialize()
    let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("hukan-pr-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    root = tmp.resolvingSymlinksInPath()
  }

  override func tearDownWithError() throws {
    controller?.window?.close()
    controller = nil
    try? FileManager.default.removeItem(at: root)
  }

  // MARK: The server

  func testTheServerIsOfferedUnderTheDesktopAppsNameWithThreeTools() {
    let names = PullRequestMCP.toolList.compactMap { $0["name"] as? String }
    XCTAssertEqual(names, ["bind_pr", "unbind_pr", "get_status"])
    XCTAssertEqual(PullRequestMCP.serverName, "ccd_pr")
    let status = PullRequestMCP.tools.first { $0.name == "get_status" }
    XCTAssertTrue(status?.description.contains("does not read the pull request's state") ?? false)
    let bind = PullRequestMCP.toolList.first { $0["name"] as? String == "bind_pr" }
    let schema = bind?["inputSchema"] as? [String: Any]
    XCTAssertEqual(schema?["required"] as? [String], ["url"])
  }

  /// `set_tags` no longer offers a pull request as an example of a tag, and points at `bind_pr`.
  func testSetTagsSendsPullRequestsToBindPR() throws {
    let setTags = try XCTUnwrap(HukanMCP.tools.first { $0.name == HukanMCP.setTagsTool })
    XCTAssertFalse(setTags.description.contains("PR: #"))
    XCTAssertTrue(setTags.description.contains("bind_pr"))
    XCTAssertFalse(ClaudeSession.tagInstruction.contains("PR: #"))
  }

  // MARK: URLs

  func testAPullRequestURLIsCutBackToItsCanonicalForm() throws {
    let link = try XCTUnwrap(
      PullRequestLink.parse(" https://GitHub.com./Owner/Repo/pull/42/files?w=1#diff "))
    XCTAssertEqual(link.host, "github.com")
    XCTAssertEqual(link.owner, "Owner")
    XCTAssertEqual(link.repository, "Repo")
    XCTAssertEqual(link.number, 42)
    XCTAssertEqual(link.url, "https://github.com/Owner/Repo/pull/42")
    XCTAssertEqual(link.chipTag, "PR: #42 <https://github.com/Owner/Repo/pull/42>")
    XCTAssertEqual(
      PullRequestLink.parse("https://ghe.example.com:443/o/r/pull/7")?.url,
      "https://ghe.example.com/o/r/pull/7")
    XCTAssertEqual(
      PullRequestLink.parse("https://ghe.example.com:8443/o/r/pull/7")?.host,
      "ghe.example.com:8443")
  }

  func testWhatIsNotAGitHubPullRequestURLIsRefused() {
    for url in [
      "", "github.com/o/r/pull/1", "http://github.com/o/r/pull/1",
      "https://github.com/o/r/issues/1", "https://github.com/o/r/pull/", "https://github.com/o/r",
      "https://github.com/o/r/pull/abc", "https://github.com/o/r/pull/0",
      "https://github.com//r/pull/1", "https://gitlab.com/o/r/-/merge_requests/1",
      "https://user@github.com/o/r/pull/1",
    ] {
      XCTAssertNil(PullRequestLink.parse(url), url)
    }
  }

  // MARK: Hosts

  func testHostsAreNormalized() {
    XCTAssertEqual(GitHubHosts.normalized("GitHub.COM"), "github.com")
    XCTAssertEqual(GitHubHosts.normalized("ghe.example.com."), "ghe.example.com")
    XCTAssertEqual(GitHubHosts.normalized("ghe.example.com:443"), "ghe.example.com")
    XCTAssertEqual(GitHubHosts.normalized("ghe.example.com.:443"), "ghe.example.com")
    XCTAssertEqual(GitHubHosts.normalized("ghe.example.com:8443"), "ghe.example.com:8443")
    XCTAssertEqual(
      GitHubHosts.host(fromEnvironmentValue: "https://GHE.example.com/"), "ghe.example.com")
    XCTAssertNil(GitHubHosts.host(fromEnvironmentValue: "  "))
  }

  /// The top-level keys and nothing else: not the nested users, not a comment.
  func testTheHostsFileIsReadForItsTopLevelKeys() {
    let text = """
      github.com:
          git_protocol: https
          users:
              someone:
          user: someone
      # old.example.com:
      GHE.Example.com.:   \r
      "quoted": value
      ghe2.example.com:443:
      """
    XCTAssertEqual(
      GitHubHosts.hosts(inHostsFile: text),
      ["github.com", "ghe.example.com", "ghe2.example.com"])
  }

  func testTheHostsFileIsFoundWhereGhKeepsIt() {
    let home = URL(fileURLWithPath: "/Users/me")
    XCTAssertEqual(
      GitHubHosts.hostsFile(environment: [:], home: home).path, "/Users/me/.config/gh/hosts.yml")
    XCTAssertEqual(
      GitHubHosts.hostsFile(environment: ["XDG_CONFIG_HOME": "/x"], home: home).path,
      "/x/gh/hosts.yml")
    XCTAssertEqual(
      GitHubHosts.hostsFile(
        environment: ["XDG_CONFIG_HOME": "/x", "GH_CONFIG_DIR": "/g"], home: home
      ).path, "/g/hosts.yml")
  }

  func testKnownHostsAreGitHubGHHostAndTheHostsFile() throws {
    let config = root.appendingPathComponent("gh")
    try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
    try "ghe.example.com:\n    user: me\n".write(
      to: config.appendingPathComponent("hosts.yml"), atomically: true, encoding: .utf8)
    XCTAssertEqual(
      GitHubHosts.known(
        environment: ["GH_CONFIG_DIR": config.path, "GH_HOST": "Other.example.com"], home: root),
      ["github.com", "ghe.example.com", "other.example.com"])
    XCTAssertEqual(
      GitHubHosts.known(environment: [:], home: root.appendingPathComponent("nowhere")),
      ["github.com"], "no hosts file is github.com alone")
  }

  // MARK: Remotes

  func testRemotesAreReadInEveryFormGitWrites() {
    let expected = RemoteRepository(host: "github.com", owner: "Owner", repository: "Repo")
    for remote in [
      "https://github.com/Owner/Repo.git", "https://github.com/Owner/Repo",
      "https://github.com/Owner/Repo/", "https://user:token@github.com:443/Owner/Repo.git",
      "ssh://git@github.com/Owner/Repo.git", "ssh://git@github.com:22/Owner/Repo",
      "git@github.com:Owner/Repo.git", "github.com:Owner/Repo", "git://github.com/Owner/Repo.git",
      // GitHub's ssh endpoint over port 443, for networks that block 22.
      "ssh://git@ssh.github.com:443/Owner/Repo.git", "git@ssh.github.com:Owner/Repo.git",
    ] {
      XCTAssertEqual(RemoteRepository.parse(remote), expected, remote)
    }
    for remote in ["/srv/git/repo.git", "../repo", "file:///srv/git/o/r.git", "git@github.com:r"] {
      XCTAssertNil(RemoteRepository.parse(remote), remote)
    }
  }

  func testARemoteMatchesItsPullRequestsWhateverTheCase() throws {
    let remote = try XCTUnwrap(RemoteRepository.parse("git@GitHub.com:owner/repo.git"))
    XCTAssertTrue(
      remote.holds(try XCTUnwrap(PullRequestLink.parse("https://github.com/OWNER/Repo/pull/1"))))
    XCTAssertFalse(
      remote.holds(try XCTUnwrap(PullRequestLink.parse("https://github.com/owner/fork/pull/1"))))
    XCTAssertFalse(
      remote.holds(
        try XCTUnwrap(PullRequestLink.parse("https://ghe.example.com/owner/repo/pull/1"))))
  }

  func testEachRefusalSaysWhy() {
    let hosts: Set<String> = ["github.com"]
    let origin = "git@github.com:o/r.git"
    XCTAssertNil(
      PullRequestBinding.refusal(
        of: "https://github.com/o/r/pull/1", knownHosts: hosts, origin: origin))
    XCTAssertTrue(
      PullRequestBinding.refusal(
        of: "https://github.com/o/r/issues/1", knownHosts: hosts, origin: origin)?
        .contains("not a pull request URL hukan recognises") ?? false)
    XCTAssertTrue(
      PullRequestBinding.refusal(
        of: "https://ghe.example.com/o/r/pull/1", knownHosts: hosts, origin: origin)?
        .contains("gh auth login --hostname ghe.example.com") ?? false)
    XCTAssertTrue(
      PullRequestBinding.refusal(
        of: "https://github.com/o/fork/pull/1", knownHosts: hosts, origin: origin)?
        .contains("not this checkout's origin repository") ?? false)
    XCTAssertTrue(
      PullRequestBinding.refusal(
        of: "https://github.com/o/r/pull/1", knownHosts: hosts, origin: nil)?
        .contains("no origin remote") ?? false)
  }

  // MARK: The row

  /// A bound pull request is a chip like a `PR:` tag, in the same order; one a tag already opens
  /// is not drawn twice.
  func testABoundPullRequestIsDrawnAsAPRChip() {
    let chips = SessionTags.chips(
      tags: ["JIRA: HUK-1", "PR: #5 <https://github.com/o/r/pull/5>"],
      pullRequests: ["https://github.com/o/r/pull/12", "https://github.com/o/r/pull/5"])
    XCTAssertEqual(
      chips,
      [
        "JIRA: HUK-1", "PR: #5 <https://github.com/o/r/pull/5>",
        "PR: #12 <https://github.com/o/r/pull/12>",
      ])
    var opened: [URL] = []
    let chip = TagChip(tag: chips[2]) { opened.append($0) }
    chip.performOpen()
    XCTAssertEqual(opened, [URL(string: "https://github.com/o/r/pull/12")!])
    XCTAssertEqual(SessionTags.split(chips[2]).value, "#12")

    // A tag naming the same pull request through its files tab, in another case, still counts:
    // the tag stays as written and the binding is not drawn again.
    XCTAssertEqual(
      SessionTags.chips(
        tags: ["PR: #5 <https://github.com/O/R/pull/5/files?w=1#diff>"],
        pullRequests: ["https://github.com/o/r/pull/5"]),
      ["PR: #5 <https://github.com/O/R/pull/5/files?w=1#diff>"])
  }

  // MARK: The tools, in a window

  @discardableResult
  private func git(_ arguments: [String]) -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["git"] + arguments
    process.currentDirectoryURL = root
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try? process.run()
    process.waitUntilExit()
    return process.terminationStatus
  }

  @MainActor
  func testBindUnbindAndStatusAnswerForTheCallersCheckout() throws {
    git(["init", "-q", "-b", "main"])
    git(["remote", "add", "origin", "git@github.com:owner/repo.git"])
    XCTAssertEqual(Git.originURL(at: root), "git@github.com:owner/repo.git")

    let repository = Repository(id: root.path)
    let main = Worktree(url: root, branch: "main", repository: repository)
    repository.worktrees = [main]
    let workspace = Workspace()
    workspace.notes = SessionNotesStore(directory: nil)
    workspace.transcriptExists = { _ in true }
    workspace.repositories = [repository]
    let session = AgentSession(worktreeID: main.id)
    workspace.sessions = [session]
    let controller = WorkspaceWindowController(workspace: workspace)
    self.controller = controller

    func call(_ name: String, _ url: String? = nil) -> (ok: Bool, text: String) {
      let outcome = controller.performPullRequestTool(
        HukanMCP.Call(
          name: name, arguments: url.map { ["url": $0] } ?? [:],
          server: PullRequestMCP.serverName),
        from: session)
      switch outcome {
      case .text(let text): return (true, text)
      case .error(let text): return (false, text)
      case .image: return (false, "image")
      }
    }

    XCTAssertTrue(call("bind_pr", "https://github.com/Owner/Repo/pull/3/files").ok)
    XCTAssertTrue(call("bind_pr", "https://github.com/Owner/Repo/pull/3").text.hasPrefix("Already"))
    XCTAssertTrue(call("bind_pr", "https://github.com/owner/repo/pull/1").ok)
    XCTAssertEqual(
      session.pullRequests,
      ["https://github.com/Owner/Repo/pull/3", "https://github.com/owner/repo/pull/1"])
    XCTAssertFalse(call("bind_pr", "https://github.com/someone/else/pull/1").ok)
    XCTAssertEqual(session.pullRequests.count, 2, "a refused URL binds nothing")
    XCTAssertEqual(workspace.note(for: session).pullRequests, session.pullRequests)

    let status = call("get_status")
    XCTAssertTrue(status.ok)
    let json = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(status.text.utf8)) as? [String: Any])
    let entries = try XCTUnwrap(json["pull_requests"] as? [[String: Any]])
    XCTAssertEqual(entries.map { $0["number"] as? Int }, [3, 1])
    XCTAssertEqual(entries.first?["repository"] as? String, "Owner/Repo")
    XCTAssertEqual(entries.first?["host"] as? String, "github.com")
    XCTAssertTrue(call("bind_pr", "https://github.com/OWNER/REPO/pull/1").text.hasPrefix("Already"))
    XCTAssertEqual(session.pullRequests.count, 2, "another spelling is the same pull request")
    XCTAssertTrue(call("get_status", "https://github.com/owner/repo/pull/1").ok)
    XCTAssertTrue(call("get_status", "https://github.com/OWNER/repo/pull/1").ok)
    XCTAssertFalse(call("get_status", "https://github.com/owner/repo/pull/2").ok)

    XCTAssertFalse(call("unbind_pr", "https://github.com/owner/repo/pull/2").ok)
    XCTAssertTrue(call("unbind_pr", "https://github.com/Owner/REPO/pull/1").ok)
    XCTAssertEqual(session.pullRequests, ["https://github.com/Owner/Repo/pull/3"])

    // Scripting reads them back, one a line.
    let scripted = SDSession(
      uuid: session.id, workspace: workspace, window: try XCTUnwrap(controller.window))
    XCTAssertEqual(scripted.pullRequests, "https://github.com/Owner/Repo/pull/3")
  }
}
