import Foundation

/// A pull request a session is bound to (`ccd_pr`'s `bind_pr`), as its URL names it.
///
/// GitHub's shape only, `https://<host>/<owner>/<repo>/pull/<number>` — github.com and GitHub
/// Enterprise, which serves the same paths under its own host. Anything after the number (`/files`,
/// a query, a fragment) is the same pull request, so the binding keeps the URL cut back to it, and
/// two spellings of one pull request are one binding.
struct PullRequestLink: Equatable {
  /// `GitHubHosts.normalized`.
  let host: String
  let owner: String
  let repository: String
  let number: Int

  /// The canonical URL, which is what is stored and drawn.
  var url: String { "https://\(host)/\(owner)/\(repository)/pull/\(number)" }

  /// The tag a row's chip is drawn from: the kind a `PR:` tag has, so it lands on the colour one
  /// would get, and the address, so a click opens it the way a tag's does (`SessionTags`).
  var chipTag: String { "PR: #\(number) <\(url)>" }

  /// Whether `other` is the same pull request, however its URL is spelt: GitHub takes owners and
  /// repository names in any case, so `/Owner/Repo/pull/42` and `/owner/repo/pull/42` are one.
  func isSame(as other: PullRequestLink) -> Bool {
    host == other.host && number == other.number
      && owner.caseInsensitiveCompare(other.owner) == .orderedSame
      && repository.caseInsensitiveCompare(other.repository) == .orderedSame
  }

  static func parse(_ string: String) -> PullRequestLink? {
    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let components = URLComponents(string: trimmed),
      components.scheme?.lowercased() == "https", let rawHost = components.host,
      !rawHost.isEmpty, components.user == nil
    else { return nil }
    let host = GitHubHosts.normalized(rawHost + (components.port.map { ":\($0)" } ?? ""))
    // Past the empty string before the leading slash.
    let parts = Array(
      components.path.split(separator: "/", omittingEmptySubsequences: false).dropFirst())
    guard parts.count >= 4 else { return nil }
    let (owner, repository, pull, number) = (parts[0], parts[1], parts[2], parts[3])
    guard !owner.isEmpty, !repository.isEmpty, pull == "pull",
      number.allSatisfy(\.isASCII), let value = Int(number), value > 0
    else { return nil }
    return PullRequestLink(
      host: host, owner: String(owner), repository: String(repository), number: value)
  }
}

/// The hosts `gh` knows — decided as the desktop app decides it, without running `gh`: github.com,
/// the host `GH_HOST` names, and each host `gh auth login` wrote into its `hosts.yml`.
enum GitHubHosts {
  /// A host as compared: lower case, without a trailing dot or the port https implies.
  static func normalized(_ host: String) -> String {
    var host = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if host.hasSuffix(":443") { host.removeLast(4) }
    if host.hasSuffix(".") { host.removeLast() }
    return host
  }

  /// Where `gh` keeps its `hosts.yml`: `$GH_CONFIG_DIR`, else `$XDG_CONFIG_HOME/gh`, else
  /// `~/.config/gh` — `gh`'s own order.
  static func hostsFile(environment: [String: String], home: URL) -> URL {
    if let directory = environment["GH_CONFIG_DIR"], !directory.isEmpty {
      return URL(fileURLWithPath: directory).appendingPathComponent("hosts.yml")
    }
    if let directory = environment["XDG_CONFIG_HOME"], !directory.isEmpty {
      return URL(fileURLWithPath: directory).appendingPathComponent("gh/hosts.yml")
    }
    return home.appendingPathComponent(".config/gh/hosts.yml")
  }

  /// The top-level keys of a `hosts.yml` — one per host signed in to. Read by line, not as YAML:
  /// a top-level key is a line that starts at the margin and ends at its colon, and nothing else in
  /// the file is.
  static func hosts(inHostsFile text: String) -> [String] {
    let key = #/^([^\s#][^\s]*):\s*$/#
    return text.split(whereSeparator: \.isNewline).compactMap { line in
      (try? key.wholeMatch(in: String(line))).map { normalized(String($0.output.1)) }
    }
  }

  /// `GH_HOST` as a host: a bare name, or a URL whose host is taken.
  static func host(fromEnvironmentValue value: String) -> String? {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if trimmed.contains("://") {
      guard let components = URLComponents(string: trimmed), let host = components.host else {
        return nil
      }
      return normalized(host + (components.port.map { ":\($0)" } ?? ""))
    }
    return normalized(trimmed)
  }

  static func known(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    home: URL = FileManager.default.homeDirectoryForCurrentUser
  ) -> Set<String> {
    var hosts: Set<String> = ["github.com"]
    if let value = environment["GH_HOST"], let host = host(fromEnvironmentValue: value) {
      hosts.insert(host)
    }
    if let text = try? String(
      contentsOf: hostsFile(environment: environment, home: home), encoding: .utf8)
    {
      hosts.formUnion(self.hosts(inHostsFile: text))
    }
    return hosts
  }
}

/// The repository a git remote's URL names: its host, owner and name. Https, ssh and scp-like
/// (`git@host:owner/repo.git`) all name it the same way.
struct RemoteRepository: Equatable {
  let host: String
  let owner: String
  let repository: String

  static func parse(_ remote: String) -> RemoteRepository? {
    let trimmed = remote.trimmingCharacters(in: .whitespacesAndNewlines)
    var host: String
    let path: Substring
    if trimmed.contains("://") {
      guard let components = URLComponents(string: trimmed), let raw = components.host,
        !raw.isEmpty
      else { return nil }
      // An ssh port is the ssh server's, not the web's; an https one other than 443 is part of
      // the address the pull request's URL carries too.
      let scheme = components.scheme?.lowercased()
      let port = scheme == "https" || scheme == "http" ? components.port.map { ":\($0)" } : nil
      host = GitHubHosts.normalized(raw + (port ?? ""))
      path = Substring(components.path)
    } else {
      // scp-like: `[user@]host:path`. A colon before any slash is what tells it from a local path.
      guard let colon = trimmed.firstIndex(of: ":"),
        !trimmed[..<colon].contains("/")
      else { return nil }
      let authority = trimmed[..<colon]
      let name = authority.split(separator: "@").last.map(String.init) ?? ""
      guard !name.isEmpty else { return nil }
      host = GitHubHosts.normalized(name)
      path = trimmed[trimmed.index(after: colon)...]
    }
    // GitHub's ssh endpoint for networks that block port 22 (`ssh://git@ssh.github.com:443/…`) is
    // github.com's repository under another name; only its ssh side has one, so the https forms
    // above never reach it.
    if host == "ssh.github.com" { host = "github.com" }
    let parts = path.split(separator: "/")
    guard parts.count == 2 else { return nil }
    var repository = String(parts[1])
    if repository.lowercased().hasSuffix(".git") { repository.removeLast(4) }
    guard !repository.isEmpty else { return nil }
    return RemoteRepository(host: host, owner: String(parts[0]), repository: repository)
  }

  /// Whether `link` is a pull request of this repository. Case-insensitive throughout, as GitHub
  /// treats owners and names.
  func holds(_ link: PullRequestLink) -> Bool {
    host == link.host
      && owner.caseInsensitiveCompare(link.owner) == .orderedSame
      && repository.caseInsensitiveCompare(link.repository) == .orderedSame
  }

  var display: String { "\(owner)/\(repository) on \(host)" }
}

/// What `ccd_pr`'s tools answer, given a session's bindings and where it stands. Kept apart from
/// the window so each refusal can be checked without one.
enum PullRequestBinding {
  /// Why `url` cannot be bound, or nil when it can. `origin` is the checkout's `origin` remote,
  /// nil when it has none.
  static func refusal(of url: String, knownHosts: Set<String>, origin: String?) -> String? {
    guard let link = PullRequestLink.parse(url) else { return notAPullRequest(url) }
    guard knownHosts.contains(link.host) else {
      return "\(link.host) is not a host gh is signed in to, so hukan does not take it for a "
        + "GitHub host. If it is a GitHub Enterprise server, the user can sign in with "
        + "`gh auth login --hostname \(link.host)`; then bind it again."
    }
    guard let origin, let remote = RemoteRepository.parse(origin) else {
      return "This checkout has no origin remote hukan can read as a GitHub repository, so "
        + "\(link.url) cannot be checked against it."
    }
    guard remote.holds(link) else {
      return "\(link.owner)/\(link.repository) on \(link.host) is not this checkout's origin "
        + "repository (\(remote.display)). Bind only a pull request of the repository this "
        + "session works in."
    }
    return nil
  }

  static func notAPullRequest(_ url: String) -> String {
    "\(url.isEmpty ? "That" : "\u{201C}\(url)\u{201D}") is not a pull request URL hukan "
      + "recognises: expected https://<host>/<owner>/<repo>/pull/<number>."
  }

  /// The bindings, or the one `url` names, as `get_status` answers with them.
  static func status(of bound: [String], asking url: String?) -> HukanMCP.Outcome {
    var links = bound.compactMap(PullRequestLink.parse)
    if let url {
      guard let asked = PullRequestLink.parse(url) else { return .error(notAPullRequest(url)) }
      guard let held = links.first(where: { $0.isSame(as: asked) }) else {
        return .error("\(asked.url) is not bound to this session.")
      }
      links = [held]
    }
    let entries: [[String: Any]] = links.map {
      [
        "url": $0.url, "host": $0.host, "repository": "\($0.owner)/\($0.repository)",
        "number": $0.number,
      ]
    }
    let answer: [String: Any] = [
      "pull_requests": entries,
      "note": "hukan does not read the pull request's state; ask `gh pr view` for it.",
    ]
    guard
      let data = try? JSONSerialization.data(
        withJSONObject: answer, options: [.prettyPrinted, .sortedKeys]),
      let text = String(data: data, encoding: .utf8)
    else { return .error("the bindings could not be written out") }
    return .text(text)
  }
}
