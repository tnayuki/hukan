import Foundation

/// The desktop app's pull-request server, `ccd_pr`, hosted by hukan under the same name — three of
/// its tools, and only as a local record.
///
/// The app binds a session to the pull request its work went into, and an agent that learnt the
/// app calls `mcp__ccd_pr__bind_pr` after it opens one. Hosting the server under its own name, as
/// `ccd_window` is (`WindowMCP`), is what lets that habit land here unchanged: the binding is what
/// puts the pull request on the session's row. The server rides the session's stream exactly as
/// `HukanMCP` does; only the name and the tool list differ.
///
/// What is not taken is everything that reads or acts on GitHub: the app's `get_status` answers
/// with the pull request's state, checks and reviews, and `set_monitor` and `set_auto_merge` act on
/// them — all of it the GitHub API, which is not among hukan's outbound requests. So `get_status`
/// answers with the bindings alone and says so, and the other two are not offered rather than
/// offered and refused.
enum PullRequestMCP {
  static let serverName = "ccd_pr"

  static let bindTool = "bind_pr"
  static let unbindTool = "unbind_pr"
  static let getStatusTool = "get_status"

  private static let urlProperty: [String: Any] = [
    "type": "string",
    "description": "The pull request's URL, https://<host>/<owner>/<repo>/pull/<number>.",
  ]

  static let tools: [HukanMCP.Tool] = [
    HukanMCP.Tool(
      name: bindTool,
      description:
        "Bind this session to a pull request by its URL, so the user's list of sessions shows it "
        + "on this session's row and a click there opens it. Nothing is picked up automatically: "
        + "call this right after you open a pull request (for example once `gh pr create` prints "
        + "its URL), or when the user names one this session is working on. The repository must "
        + "be this checkout's origin, on github.com or a GitHub Enterprise host gh is signed in "
        + "to; any other URL is refused with the reason. A session can hold several; binding one "
        + "already bound changes nothing. Record pull requests here rather than as tags.",
      inputSchema: [
        "type": "object",
        "properties": ["url": urlProperty],
        "required": ["url"],
        "additionalProperties": false,
      ],
      // Reached for unasked, right after a pull request is opened — which a tool seen by name
      // alone would not be (see `HukanMCP.Tool.alwaysLoad`).
      alwaysLoad: true,
      searchHint: "pull request, PR: record that this session opened or works on a PR"),
    HukanMCP.Tool(
      name: unbindTool,
      description:
        "Unbind a pull request from this session by its URL — one bound by mistake, or one this "
        + "session's work no longer goes into. Only the binding goes; the pull request itself is "
        + "untouched. A URL that is not bound to this session is refused.",
      inputSchema: [
        "type": "object",
        "properties": ["url": urlProperty],
        "required": ["url"],
        "additionalProperties": false,
      ],
      searchHint: "pull request, PR: stop showing a PR on this session"),
    HukanMCP.Tool(
      name: getStatusTool,
      description:
        "List the pull requests bound to this session with bind_pr: each one's URL, host, "
        + "owner/repo and number. Pass url to ask about one of them. hukan does not read the pull "
        + "request's state — open, merged, checks, reviews — so ask `gh pr view` for that.",
      inputSchema: [
        "type": "object",
        "properties": ["url": urlProperty],
        "additionalProperties": false,
      ],
      annotations: ["readOnlyHint": true],
      searchHint: "pull request, PR: which PRs this session is bound to"),
  ]

  static var toolList: [[String: Any]] { HukanMCP.listing(tools) }
}
