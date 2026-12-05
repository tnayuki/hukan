import Foundation

/// The desktop app's session-management server, `ccd_session_mgmt`, hosted by hukan under the same
/// name — the tools that list the person's other sessions and call the rail's own actions on them.
///
/// The app gives every Code-tab session this server so the agent can answer "what else is going
/// on" and tidy up when the person asks. Hosting it under its own name, as `ccd_window` and
/// `ccd_pr` are, lets an agent that learnt the app call the same tools here. It rides the
/// session's stream exactly as `HukanMCP` does; only the name and the tool list differ.
///
/// Names and arguments are the desktop app's (18.19841.1); the descriptions are its text less what
/// hukan lacks — the cloud, SSH hosts, pull-request state, pinning, sidebar sections. Taken in
/// this round: listing and reading sessions, and the acts the rail already has — archive,
/// unarchive, delete, stop, rename, detach — plus the composer's model, mode and effort, Remote
/// Control and the usage readings. Not yet: `list_events` and `search_session_transcripts`. Never:
/// fast mode, output style and clear (hukan has no control for them), `send_message` (the app's own
/// deprecated path; sessions speak through Claude Code's messaging), and `read_cloud_session` and
/// `export_transcript` (outside hukan's reach or purpose).
///
/// No tool is loaded with the conversation: they are reached for when the person asks, which a
/// description seen on search is enough for, and nothing in the system prompt names them.
enum SessionManagementMCP {
  static let serverName = "ccd_session_mgmt"

  static let listSessionsTool = "list_sessions"
  static let getSessionTool = "get_session"
  static let archiveSessionTool = "archive_session"
  static let unarchiveSessionTool = "unarchive_session"
  static let deleteSessionTool = "delete_session"
  static let stopSessionTool = "stop_session"
  static let setTitleTool = "set_session_title"
  static let setModelTool = "set_session_model"
  static let setPermissionModeTool = "set_session_permission_mode"
  static let setEffortTool = "set_session_effort"
  static let setRemoteControlTool = "set_remote_control"
  static let getUsageTool = "get_usage"
  static let detachSessionTool = "detach_session"

  /// The longest batch `delete_session` takes, the desktop app's figure.
  static let deleteLimit = 25
  /// The longest title `set_session_title` takes, in visible characters — the desktop app's.
  static let titleLimit = 200
  /// The rows `list_sessions` answers with when no `limit` is given, the desktop app's default.
  static let defaultLimit = 20

  /// The permission modes from least to most the agent may do unasked — what "a more permissive
  /// mode" is measured on. Spelled as the engine spells them, so this stays free of the app's
  /// `PermissionMode`.
  static let permissionModes = ["plan", "default", "acceptEdits", "auto", "bypassPermissions"]

  /// The effort levels from least to most.
  static let efforts = ["low", "medium", "high", "xhigh", "max"]

  private static let reading: [String: Any] = ["readOnlyHint": true, "openWorldHint": false]
  private static let acting: [String: Any] = [
    "readOnlyHint": false, "destructiveHint": false, "openWorldHint": false,
  ]

  private static func sessionID(_ description: String) -> [String: Any] {
    ["type": "string", "description": description]
  }

  private static let anySession =
    "A session_id from list_sessions or start_session, or \"self\" for this session"
  private static let otherSession = "A session_id from list_sessions or start_session"

  private static func schema(_ properties: [String: Any], required: [String]) -> [String: Any] {
    [
      "type": "object", "properties": properties, "required": required,
      "additionalProperties": false,
    ]
  }

  static let tools: [HukanMCP.Tool] = [
    HukanMCP.Tool(
      name: listSessionsTool,
      description:
        "List the user's other sessions in this window (active and optionally archived). Returns "
        + "a JSON array, most recent first, excluding this session. Each row: sessionId, title, "
        + "cwd (the worktree it stands in), branch, repository, isArchived, isRunning (a turn is "
        + "in progress), state (needs_input = waiting on the user's answer, failed = its last "
        + "turn ended on an error, working, idle), nestedUnder (the session that started it, for "
        + "a side session still nested), live (an engine process holds it), heldElsewhere (that "
        + "process is not this app's: it can be read, not acted on), lastActivityAt, tags, "
        + "pullRequests (the URLs bound with bind_pr; prNumber is the newest one's number — the "
        + "pull request's state is not read), and group (the group the user put its repository "
        + "in; sessions are not grouped here, repositories are). permissionMode is given only "
        + "for sessions this session started; startedBy and name only for rows linked to this "
        + "session (started from it, from the session that started it, and so on). `group` "
        + "filters by a group's id or exact name; `linked` keeps only the linked rows. Metadata "
        + "only — no conversation content.",
      inputSchema: schema(
        [
          "include_archived": [
            "type": "boolean", "description": "Include archived sessions (default false)",
          ],
          "limit": [
            "type": "number",
            "description": "The most rows to return (default \(defaultLimit))",
          ],
          "group": [
            "type": "string",
            "description": "Only sessions whose repository is in this group, by id or exact name",
          ],
          "linked": [
            "type": "boolean",
            "description": "Only sessions linked to this one through start_session",
          ],
        ], required: []),
      annotations: reading,
      searchHint: "list other sessions: what is running, waiting, archived"),
    HukanMCP.Tool(
      name: getSessionTool,
      description:
        "Get detailed metadata for a single session by ID, or for this session with \"self\": "
        + "everything list_sessions gives, plus createdAt, model, effort, the worktree (path, "
        + "branch, whether it is the main checkout or has been removed), parentSessionId, "
        + "detached, and the ids of the conversations a /clear replaced under it. Metadata only "
        + "— no conversation content.",
      inputSchema: schema(["session_id": sessionID(anySession)], required: ["session_id"]),
      annotations: reading,
      searchHint: "details of one session: model, effort, worktree, branch"),
    HukanMCP.Tool(
      name: archiveSessionTool,
      description:
        "Archive a session: stop its engine and move its row under Archived, as the user's "
        + "Archive does. Its conversation stays and the next message resumes it; side sessions it "
        + "started that have nothing left to do are archived with it. Nothing is done to its "
        + "worktree — this app never removes one. Only call it after the user has explicitly "
        + "agreed to archive that session, never speculatively. A session that is working, "
        + "waiting on the user, or open in another process is refused. With \"self\", this "
        + "conversation ends after the result. The user is asked first on a card unless this "
        + "session's permission mode is auto or bypassPermissions.",
      inputSchema: schema(
        [
          "session_id": sessionID(anySession),
          "reason": ["type": "string", "description": "Why, in a line, shown to the user"],
        ], required: ["session_id"]),
      annotations: acting,
      searchHint: "archive a session (put it away)"),
    HukanMCP.Tool(
      name: unarchiveSessionTool,
      description:
        "Unarchive a session: its row comes back out of Archived. Nothing is started. The user "
        + "is asked first on a card, except for a session this session started or when this "
        + "session's permission mode is auto or bypassPermissions.",
      inputSchema: schema(["session_id": sessionID(otherSession)], required: ["session_id"]),
      annotations: acting,
      searchHint: "unarchive a session"),
    HukanMCP.Tool(
      name: deleteSessionTool,
      description:
        "Delete sessions for good, as the user's Delete does: each one's conversation is removed "
        + "from Claude Code's store along with its virtual machines, and cannot be brought back. "
        + "Worktrees and branches are not touched. Only call it after the user has explicitly "
        + "agreed to delete those sessions, never speculatively; prefer archive_session when they "
        + "only want them out of the way. One card asks the user about the whole call, whatever "
        + "this session's permission mode. A session that is working, waiting on the user, open "
        + "in another process or holding an unsaved edit is skipped, and the result names it. "
        + "At most \(deleteLimit) per call.",
      inputSchema: schema(
        [
          "session_ids": [
            "type": "array", "items": ["type": "string"], "maxItems": deleteLimit,
            "description": "The session_ids to delete, from list_sessions",
          ],
          "reason": ["type": "string", "description": "Why, in a line, shown to the user"],
        ], required: ["session_ids"]),
      annotations: [
        "readOnlyHint": false, "destructiveHint": true, "openWorldHint": false,
      ],
      searchHint: "delete sessions permanently"),
    HukanMCP.Tool(
      name: stopSessionTool,
      description:
        "Stop another session's in-flight turn — the same as the user pressing Stop there. The "
        + "session stays, and its next message resumes it. An idle or archived session is left "
        + "alone, and so is one waiting on the user's answer, which is theirs to give. Not for "
        + "\"self\". The user is asked first on a card, except for a session this session started "
        + "or when this session's permission mode is auto or bypassPermissions.",
      inputSchema: schema(["session_id": sessionID(otherSession)], required: ["session_id"]),
      annotations: acting,
      searchHint: "stop or interrupt another session's turn"),
    HukanMCP.Tool(
      name: setTitleTool,
      description:
        "Rename a session. The name is written into its conversation by its engine, so every "
        + "list of it shows the same one; a session with no engine running cannot be renamed "
        + "until it is. A name the user chose themselves is replaced only after they agree on a "
        + "card (unless this session's permission mode is bypassPermissions); a name drawn up "
        + "automatically is replaced without asking. 1 to \(titleLimit) characters.",
      inputSchema: schema(
        [
          "session_id": sessionID(anySession),
          "title": ["type": "string", "description": "The new name"],
        ], required: ["session_id", "title"]),
      annotations: acting,
      searchHint: "rename a session, set its title"),
    HukanMCP.Tool(
      name: setModelTool,
      description:
        "Switch another session's model, as its model picker does: applied at once while its "
        + "engine runs, and kept for its next start. Not for \"self\". No card for a session this "
        + "session started moving to the same model family or a cheaper one; otherwise the user "
        + "is asked first.",
      inputSchema: schema(
        [
          "session_id": sessionID(otherSession),
          "model": ["type": "string", "description": "A model id or alias, e.g. \"sonnet\""],
        ], required: ["session_id", "model"]),
      annotations: acting,
      searchHint: "change a session's model"),
    HukanMCP.Tool(
      name: setPermissionModeTool,
      description:
        "Set a session's permission mode, as its mode picker does: \"plan\", \"default\", "
        + "\"acceptEdits\", \"auto\" or \"bypassPermissions\", in that order from the least the "
        + "agent may do unasked to the most. A move to a more permissive mode is always asked of "
        + "the user on a card, whatever this session's own mode. The same or a less permissive "
        + "mode is set without asking for \"self\" and for a session this session started; for "
        + "any other session the user is asked.",
      inputSchema: schema(
        [
          "session_id": sessionID(anySession),
          "mode": [
            "type": "string", "enum": permissionModes,
            "description": "The permission mode to set",
          ],
        ], required: ["session_id", "mode"]),
      annotations: acting,
      searchHint: "change a session's permission mode (plan, auto, bypass)"),
    HukanMCP.Tool(
      name: setEffortTool,
      description:
        "Set another session's reasoning effort. Effort is fixed when a session's engine starts, "
        + "so it is stored and takes effect at the next start: an idle session whose engine is "
        + "running is restarted for it now (its conversation is resumed), and the result says "
        + "which happened. Not for \"self\". No card for a session this session started at or "
        + "below this session's own effort; otherwise the user is asked first.",
      inputSchema: schema(
        [
          "session_id": sessionID(otherSession),
          "effort": [
            "type": "string", "enum": efforts, "description": "The reasoning effort",
          ],
        ], required: ["session_id", "effort"]),
      annotations: acting,
      searchHint: "change a session's reasoning effort"),
    HukanMCP.Tool(
      name: setRemoteControlTool,
      description:
        "Turn Remote Control on or off for a session: while on, its conversation can be "
        + "continued from claude.ai or the Claude app on the user's phone. Only when the user "
        + "asks. Needs the session's engine running. The address is shown to the user in that "
        + "session, never returned here. The user is asked first on a card unless this session's "
        + "permission mode is auto or bypassPermissions.",
      inputSchema: schema(
        [
          "session_id": sessionID(anySession),
          "enabled": ["type": "boolean", "description": "true = on, false = off"],
        ], required: ["session_id", "enabled"]),
      annotations: acting,
      searchHint: "remote control: continue a session from the phone"),
    HukanMCP.Tool(
      name: getUsageTool,
      description:
        "Read the account's plan usage (the session and weekly limits, percent used and when "
        + "each resets) and how full a session's context window is. Read-only. session_id "
        + "defaults to \"self\".",
      inputSchema: schema(["session_id": sessionID(anySession)], required: []),
      annotations: reading,
      searchHint: "plan usage, rate limits, context window"),
    HukanMCP.Tool(
      name: detachSessionTool,
      description:
        "Move a side session to top level: it stops nesting under the session that started it, "
        + "and that session is no longer told when its turns end. Conversation, folder and "
        + "settings are unchanged. Only for a session this session started, or \"self\" when "
        + "another session started this one.",
      inputSchema: schema(
        ["session_id": sessionID("\"self\", or the session_id a start_session result reported")],
        required: ["session_id"]),
      annotations: acting,
      searchHint: "detach a side session to top level"),
  ]

  static var toolList: [[String: Any]] { HukanMCP.listing(tools) }

  /// Where a mode stands from least permissive to most; nil for a name that is no mode.
  static func permissionRank(_ mode: String) -> Int? { permissionModes.firstIndex(of: mode) }
}
