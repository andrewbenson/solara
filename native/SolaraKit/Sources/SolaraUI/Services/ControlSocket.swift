import Darwin
import Foundation
import SolaraEngine
import SolaraModel
import SolaraStore

@MainActor
public final class ControlSocket {
  @MainActor
  public final class TextRequest {
    public let tabId: String
    private var cancelled = false
    private let permitted: @MainActor () -> Bool
    public var documentCurrent: @MainActor () -> Bool = { true }

    init(tabId: String, permitted: @escaping @MainActor () -> Bool) {
      self.tabId = tabId
      self.permitted = permitted
    }

    func cancel() { cancelled = true }

    public func canIssue() -> Bool {
      !cancelled && permitted() && documentCurrent() && !cancelled
    }
  }

  public typealias ToolRunner = @MainActor (String, JSONObject, AgentAccess, String, Int,
    @escaping @MainActor () -> Bool, @escaping @MainActor (String) -> Void) -> Void

  public struct ToolTarget {
    let current: @MainActor () -> Bool
    let run: ToolRunner

    public init(current: @escaping @MainActor () -> Bool, run: @escaping ToolRunner) {
      self.current = current
      self.run = run
    }
  }

  public var toolTarget: @MainActor (String, String, Profile) -> ToolTarget? = { _, _, _ in nil }
  public var cancelTool: @MainActor (String) -> Void = { _ in }

  public typealias TextReader = @MainActor (TextRequest, @escaping @MainActor (String?) -> Void) -> Void
  public static let textLimit = 524288
  private let grants: AgentGrants
  private let wire: ControlWire
  private let directory: URL
  private var path: String { directory.appending(path: "v1.sock").path }
  private let reserved = ["terminal": "cli.key", "raycast": "raycast.key"]

  private func reservedPath(_ client: String) -> String? {
    reserved[client].map { directory.appending(path: $0).path }
  }

  private let state: @MainActor () -> BrowserState?
  private let text: TextReader
  public var workspace: () -> Store? = { nil }
  public var changed: (BrowserState, BrowserState, String?) -> Void = { _, _, _ in }
  public var developerPicture: (String, @escaping @MainActor (Data?) -> Void) -> Void = { _, done in done(nil) }
  public var history: (String) -> [HistoryEntry] = { _ in [] }
  public var cpu: ([String], @escaping @MainActor ([String: TabCPUSample]) -> Void) -> Void = { _, done in done([:]) }
  public var renderers: () -> [String: pid_t] = { [:] }
  public var memory: ([String], @escaping @MainActor ([String: Double]) -> Void) -> Void = { _, done in done([:]) }
  private let instance = UUID().uuidString
  public var update: (String, String?) -> JSONObject = { _, _ in ["status": "unavailable"] }
  public var interruptions: (@escaping @MainActor (JSONObject) -> Void) -> Void = { $0([:]) }
  public var bugURL: (String) -> String? = { _ in nil }
  public var downloadFile: ((DownloadAction, Download) -> Bool)?
  public var download: ((DownloadAction, String) -> Void)?
  public static func recognizesMenuName(_ name: String) -> Bool { ControlMenuPolicy.rule(name) != nil }
  public var menuWindowIsKey: (String) -> Bool = { _ in true }
  public var menuRows: (String) -> [(name: String, title: String, shortcut: String, available: Bool)] = { _ in [] }
  public var performMenu: (String, String) -> Bool = { _, _ in false }
  public var reload: (String, Bool) -> Bool = { _, _ in false }
  private var keys = [String: String]()
  private var registrations = [String: UUID]()

  private func credential(_ id: UUID) -> String {
    directory.appending(path: id.uuidString + ".key").path
  }

  private var listener: DispatchSourceRead?
  private var monitor: DispatchSourceFileSystemObject?
  private var connections = [Int32: Connection]()
  private var inode: ino_t?

  public init(root: URL, resources: URL, state: @escaping @MainActor () -> BrowserState?, text: @escaping TextReader) throws {
    grants = AgentGrants(root: root)
    directory = root.appending(path: "Control")
    RecordingFile.removeAbandoned(in: directory)
    wire = try ControlWire(resources)
    self.state = state
    self.text = text
  }

  public func refresh() throws {
    do {
      let policy = grants.read()
      guard policy.enabled else { stop(); return }
      if listener == nil { try start() }
      try watch()
      let live = grants.read()
      guard live.enabled else { stop(); return }
      setAgentsEnabled(true)
      let ids = live.clients.values.compactMap(\.registration)
      guard Set(ids).count == ids.count, reserved.keys.allSatisfy({ live.clients[$0]?.registration == nil }) else { throw ControlRefusal.denied }
      for client in keys.keys where live.clients[client] == nil || registrations[client] != live.clients[client]?.registration {
        if let id = registrations.removeValue(forKey: client) { unlink(credential(id)) }
        keys[client] = nil
        for connection in connections.values where connection.client == client { closeConnection(connection) }
        if let path = reservedPath(client) { unlink(path) }
      }
      for (client, grant) in live.clients where keys[client] == nil && (reserved[client] != nil || grant.registration != nil) {
        _ = try rotate(client)
      }
      for connection in connections.values where !connection.allowed() { closeConnection(connection) }
    } catch {
      stop()
      throw error
    }
  }

  public func recheckPages() {
    for connection in connections.values where connection.working && !connection.allowed() {
      closeConnection(connection)
    }
  }

  private func watch() throws {
    let fd = open(grants.file.path, O_EVTONLY | O_NOFOLLOW)
    guard fd >= 0 else { throw ControlRefusal.denied }
    monitor?.cancel()
    let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete, .attrib, .revoke], queue: .main)
    source.setCancelHandler { close(fd) }
    source.setEventHandler { [weak self] in
      guard let self, self.monitor?.handle == fd else { return }
      try? self.refresh()
    }
    monitor = source
    source.resume()
  }

  private func setAgentsEnabled(_ enabled: Bool) {
    guard enabled != TabMenuPlan.agentsEnabled else { return }
    TabMenuPlan.agentsEnabled = enabled
    NotificationCenter.default.post(name: .init("SolaraMenuShortcutsChanged"), object: nil)
  }

  public func stop() {
    setAgentsEnabled(false)
    monitor?.cancel()
    monitor = nil
    listener?.cancel()
    listener = nil
    for connection in connections.values { closeConnection(connection) }
    if let inode, info(path)?.st_ino == inode { unlink(path) }
    inode = nil
    for client in keys.keys {
      if let path = reservedPath(client) { unlink(path) }
    }
    for id in registrations.values { unlink(credential(id)) }
    registrations.removeAll()
    keys.removeAll()
  }

  private func info(_ path: String) -> stat? {
    var entry = stat()
    return lstat(path, &entry) == 0 ? entry : nil
  }

  public func rotate(_ client: String) throws -> String {
    let policy = grants.read()
    guard listener != nil, policy.enabled, !client.isEmpty, let grant = policy.clients[client],
      reserved[client] == nil || grant.registration == nil else { throw ControlRefusal.denied }
    let key = Data((0..<32).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
    let registration = grant.registration
    if let destination = registration.map(credential) ?? reservedPath(client) {
      if let old = info(destination) {
        guard old.st_uid == getuid(), old.st_mode == S_IFREG | 0o600, old.st_nlink == 1 else { throw ControlRefusal.denied }
      }
      let temp = directory.appending(path: UUID().uuidString).path
      let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
      guard fd >= 0 else { throw ControlRefusal.denied }
      defer { close(fd); unlink(temp) }
      guard key.withCString({ write(fd, $0, key.utf8.count) }) == key.utf8.count, rename(temp, destination) == 0 else { throw ControlRefusal.denied }
    }
    registrations[client] = registration
    keys[client] = key
    for connection in connections.values where connection.client == client { closeConnection(connection) }
    return key
  }

  func client(for key: String) -> String? {
    keys.first { $0.value.utf8.elementsEqual(key.utf8) }?.key
  }

  private func start() throws {
    guard mkdir(directory.path, 0o700) == 0 || errno == EEXIST,
      let dir = info(directory.path), dir.st_uid == getuid(), dir.st_mode == S_IFDIR | 0o700 else { throw ControlRefusal.denied }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { throw ControlRefusal.denied }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8CString.map { UInt8(bitPattern: $0) }) }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw ControlRefusal.denied }
    defer { if listener == nil { close(fd) } }
    guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw ControlRefusal.denied }
    try withUnsafePointer(to: &address) { pointer in
      try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { addr in
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        if let old = info(path) {
          guard old.st_uid == getuid(), old.st_mode & S_IFMT == S_IFSOCK,
            connect(fd, addr, length) == -1, errno == ECONNREFUSED, info(path)?.st_ino == old.st_ino,
            unlink(path) == 0 else { throw ControlRefusal.denied }
        }
        guard bind(fd, addr, length) == 0 else { throw ControlRefusal.denied }
      }
    }
    inode = info(path)?.st_ino
    guard inode != nil, chmod(path, 0o600) == 0, listen(fd, 8) == 0 else { throw ControlRefusal.denied }
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
    source.setCancelHandler { close(fd) }
    source.setEventHandler { [weak self] in self?.acceptPeer(fd) }
    listener = source
    source.resume()
  }

  private func acceptPeer(_ fd: Int32) {
    guard listener?.handle == UInt(fd) else { return }
    let peer = accept(fd, nil, nil)
    guard peer >= 0 else { return }
    var uid: uid_t = 0, gid: gid_t = 0, on: Int32 = 1
    guard connections.count < 8, getpeereid(peer, &uid, &gid) == 0, uid == getuid(),
      fcntl(peer, F_SETFL, O_NONBLOCK) == 0, fcntl(peer, F_SETFD, FD_CLOEXEC) == 0,
      setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout.size(ofValue: on))) == 0
    else { close(peer); return }
    let connection = Connection(peer, deadline: .now() + .seconds(wire.timeout))
    connections[peer] = connection
    connection.reader.setEventHandler { [weak self, weak connection] in
      guard let self, let connection else { return }
      self.readFrame(connection)
    }
    connection.reader.setCancelHandler { close(peer) }
    connection.reader.resume()
    connection.timer.schedule(deadline: connection.deadline)
    connection.timer.setEventHandler { [weak self, weak connection] in
      if let connection { self?.closeConnection(connection) }
    }
    connection.timer.resume()
  }

  @MainActor
  private final class Connection {
    let fd: Int32
    let reader: DispatchSourceRead
    let timer = DispatchSource.makeTimerSource(queue: .main)
    let deadline: DispatchTime
    var client: String?
    var allowed: @MainActor () -> Bool = { true }
    var buffer = Data()
    var length: Int?
    var dispatched = false
    var recording: RecordingFile?
    var sendRecording = false
    private var activity: UUID?
    var working: Bool { activity != nil }
    private var cancel: (@MainActor (String) -> Void)?

    @discardableResult
    func beginWork(tabId: String, cancel: (@MainActor (String) -> Void)? = nil) -> String {
      precondition(activity == nil)
      let token = AgentActivity.begin(tabId: tabId)
      activity = token
      self.cancel = cancel
      return token.uuidString
    }

    @discardableResult
    func endWork(_ lease: String? = nil) -> Bool {
      guard let token = activity, lease == nil || token.uuidString == lease else { return false }
      activity = nil
      AgentActivity.end(token)
      cancel?(token.uuidString)
      cancel = nil
      return true
    }

    init(_ fd: Int32, deadline: DispatchTime) {
      self.fd = fd
      self.deadline = deadline
      reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
    }
  }

  private func closeConnection(_ connection: Connection) {
    guard connections[connection.fd] === connection else { return }
    connections[connection.fd] = nil
    connection.endWork()
    connection.recording = nil
    connection.timer.cancel()
    connection.reader.cancel()
    shutdown(connection.fd, SHUT_RDWR)
  }

  private func readFrame(_ c: Connection) {
    guard !c.dispatched, DispatchTime.now() < c.deadline else { closeConnection(c); return }
    let remaining = (c.length ?? 4) - c.buffer.count
    var bytes = [UInt8](repeating: 0, count: min(remaining, 16384))
    let count = read(c.fd, &bytes, bytes.count)
    if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
    guard count > 0 else { closeConnection(c); return }
    c.buffer.append(contentsOf: bytes.prefix(count))
    guard count == remaining else { return }
    if c.length == nil {
      let length = c.buffer.reduce(0) { $0 * 256 + Int($1) }
      guard (1...wire.requestLimit).contains(length) else { closeConnection(c); return }
      c.length = length
      c.buffer.removeAll()
      return
    }
    c.dispatched = true
    guard let request = wire.request(c.buffer) else { closeConnection(c); return }
    c.buffer = Data()
    dispatch(request, c)
  }

  private func dispatch(_ request: ControlWire.Request, _ c: Connection) {
    func fail(_ reason: ControlRefusal) {
      reply(request.id, c, error: reason)
    }
    guard let client = client(for: request.key) else { fail(.unauthorized); return }
    c.client = client
    let policy = grants.read()
    guard policy.enabled, let grant = policy.clients[client], grant.registration == registrations[client] else { fail(.unauthorized); return }
    if let reason = request.refusal { fail(reason); return }
    guard let snapshot = state() else { fail(.denied); return }
    if request.command == "_mcp_tools" {
      guard grant.registration != nil else { fail(.denied); return }
      let level = snapshot.profiles.values.map { policy.level(client: client, profile: $0, incognito: false) }.max() ?? .off
      let tools = ControlHandler.allCases.filter { wire.enabled($0) && !$0.localOnly && !$0.ownerOnly && $0.minimum <= level }
      reply(request.id, c, result: ["tools": JSONValue(tools.map(\.rawValue))])
      return
    }
    if ControlWire.appCommands[request.command] != nil {
      guard let grant = policy.clients[client], request.arguments["preview"] != true || grant.cap >= .act,
        ControlWire.allowsAppCommand(request.command, client: client, cap: grant.cap)
      else { fail(.denied); return }
      c.allowed = { [weak self, weak c] in
        guard let self, let c, self.connections[c.fd] === c, self.keys[client] == request.key, self.state() != nil else { return false }
        let live = self.grants.read()
        return live.enabled && (live.clients[client]?.cap ?? .off) >= (request.arguments["preview"] == true ? .act : request.access)
      }
      let lifecycle = request.command == "quit" || request.command == "restart"
      let result: JSONObject
      if lifecycle, request.arguments["instance"] == nil {
        result = ["instance": .string(instance), "pid": .number(Double(getpid()))]
      } else {
        guard !lifecycle || request.arguments["instance"]?.string == instance else { fail(.not_found); return }
        result = update(request.command, request.arguments["build"]?.string)
      }
      if result["instance"] != nil || (result["status"] == "staged" && request.arguments["preview"] == true) {
        interruptions { [weak self, weak c] counts in
          guard let self, let c, c.allowed() else { return }
          var report = result
          report["interruptions"] = .object(counts)
          self.reply(request.id, c, result: .object(report))
        }
      } else {
        reply(request.id, c, result: .object(result))
      }
      return
    }
    guard let handler = ControlHandler(rawValue: request.command),
      let grant = policy.clients[client], grant.cap >= request.access else { fail(.denied); return }
    let localClient = client == "terminal" || client == "raycast"
    if !localClient && (handler.localOnly || request.arguments["private"] != nil) { fail(.denied); return }
    if client == "raycast", [.delete_group, .close_duplicates, .sleep_idle].contains(handler),
      request.arguments["dry_run"] == false, request.arguments["preview"] == nil { fail(.invalid_arguments); return }
    let available = Set(snapshot.profiles.values.filter {
      policy.level(client: client, profile: $0, incognito: false) >= request.access
    }.map(\.id))
    if grant.registration != nil && available.isEmpty { fail(.denied); return }
    var plan = ControlPlan(handler: handler, args: request.arguments, state: snapshot, available: available, owner: client == "terminal")
    if handler == .run_command {
      plan.menuWindowIsKey = menuWindowIsKey
      if let store = workspace() { plan.menuAddressing = store.env }
      plan.developerProfiles = available.filter { id in
        snapshot.profiles[id].map { policy.level(client: client, profile: $0, incognito: false) >= .developer } == true
      }
    }
    plan.menu = { [menuRows] window in
      menuRows(window).map { ControlMenuItem(name: $0.name, title: $0.title, shortcut: $0.shortcut, available: $0.available) }
    }
    plan.readable = Set(snapshot.profiles.values.filter {
      policy.level(client: client, profile: $0, incognito: false) >= .read
    }.map(\.id))
    do {
      let work = try plan.resolve()
      if handler == .scripts_list || handler == .scripts_uninstall {
        let normal = snapshot.profileOrder.filter { !Ids.isIncognitoProfile($0) }
        let levels = normal.map { id in
          snapshot.profiles[id].map { policy.level(client: client, profile: $0, incognito: false) } ?? .off
        }
        let minimum = levels.min() ?? .off
        plan.receipt["showProfiles"] = .bool(minimum >= .read)
        if handler == .scripts_list { plan.receipt["repair"] = .bool(minimum == .developer) }
      }
      guard plan.profiles.isSubset(of: available) else {
        let readable = plan.profiles.allSatisfy { id in
          guard let profile = snapshot.profiles[id] else { return false }
          return policy.level(client: client, profile: profile, incognito: false) >= .read
        }
        fail(handler == .current_url || handler == .current_text || readable ? .denied : .not_found)
        return
      }
      let pageLevel: AgentAccess
      if case .page(let page) = work {
        pageLevel = policy.level(client: client, profile: page.profile, incognito: false)
      } else {
        pageLevel = .off
      }
      let rawPicture = handler == .screenshot_tab && pageLevel == .developer
      let required = rawPicture ? AgentAccess.developer : handler == .run_command ? plan.menuAccess : request.access
      let profiles = plan.authorizedProfiles
      let shared = plan.usesEngineProfiles
      let authorizedState: @MainActor (Bool) -> BrowserState? = { [weak self, weak c] samePage in
        guard let self, let c, self.connections[c.fd] === c, self.keys[client] == request.key,
          DispatchTime.now() < c.deadline, let state = self.state() else { return nil }
        let live = self.grants.read()
        guard live.enabled, let grant = live.clients[client], grant.registration == self.registrations[client], grant.cap >= required else { return nil }
        if handler == .scripts_install && state.profileOrder != snapshot.profileOrder { return nil }
        if case .page(let page) = work {
          guard let current = try? ControlPage(state, tabID: request.tabID), samePage ? page.matches(current) : page.sharesTab(current),
            state.windows[page.window]?.profileId == snapshot.windows[page.window]?.profileId,
            state.windows[page.window]?.createdAt == snapshot.windows[page.window]?.createdAt,
            live.level(client: client, profile: current.profile, incognito: false) >= required,
            live.allowsContinuation(from: policy, client: client, profile: current.profile),
            live.level(for: current.profile) == policy.level(for: page.profile), grant.cap == policy.clients[client]?.cap,
            request.tabID == nil || (state.windows[page.window]?.tabIds.contains(page.id) == true && state.windows[page.window]?.isSmall == false)
          else { return nil }
        }
        if shared {
          let engines = Set(profiles.map(snapshot.engineProfile))
          guard state.profiles.keys.allSatisfy({ id in
            !engines.contains(state.engineProfile(id)) || profiles.contains(id)
          }), profiles.allSatisfy({ state.engineProfile($0) == snapshot.engineProfile($0) }) else { return nil }
        }
        guard profiles.allSatisfy({ id in
          guard let profile = state.profiles[id], profile.createdAt == snapshot.profiles[id]?.createdAt else { return false }
          return live.level(client: client, profile: profile, incognito: false) >= required
        }) else { return nil }
        return state
      }
      let permitted: @MainActor (Bool) -> Bool = { authorizedState($0) != nil }
      c.allowed = { permitted(true) }
      guard c.allowed() else { closeConnection(c); return }
      switch work {
      case .page(let page):
        if handler.pageTool || (handler == .screenshot_tab && !rawPicture) {
          if [.performance, .page_memory, .heap_snapshot, .cpu_profile, .audit_page].contains(handler) {
            try diagnose(page, request, c, level: pageLevel, authorizedState: authorizedState)
          } else if handler == .wait_tab {
            try startWait(page, request, c, level: pageLevel, authorizedState: authorizedState)
          } else {
            try serveTool(page, request, c, level: pageLevel, permitted: permitted)
          }
        } else {
          serve(page, request, c, owner: plan.owner)
        }
      case .listing(let ids, let blocked):
        let result = try plan.listing(ids, blocked: blocked, history: history)
        if let tabs = result["tabs"]?.array, handler == .power || request.arguments["cpu"] == true {
          let awake = tabs.filter { $0["asleep"] == false }
          let targets = awake.compactMap { $0["id"]?.string }
          c.allowed = {
            guard let state = authorizedState(true) else { return false }
            return targets.allSatisfy { id in
              guard let tab = state.tabs[id] else { return true }
              return tab.profileId == snapshot.tabs[id]?.profileId && state.windows[tab.windowId]?.incognito == false
            }
          }
          if handler == .power {
            let visible = Set(targets)
            func hasHiddenPages(_ state: BrowserState) -> Bool {
              blocked > 0 || state.windows.values.contains(where: \.incognito)
                || state.profiles.keys.contains { !Ids.isIncognitoProfile($0) && !ids.contains($0) }
            }
            let first = PowerSample.read(renderers(), visible: visible, hasHiddenPages: hasHiddenPages(snapshot))
            let seconds = request.arguments["seconds"]?.number ?? 2
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self, weak c] in
              guard let self, let c, c.allowed(), let state = self.state() else { return }
              let last = PowerSample.read(self.renderers(), visible: visible, hasHiddenPages: hasHiddenPages(state))
              self.reply(request.id, c, result: last.report(since: first, tabs: awake, blocked: blocked))
            }
          } else {
            sampleCPU(request.id, c, tabs: tabs, ids: targets, blocked: blocked)
          }
          return
        }
        guard request.arguments["memory"] == true, let tabs = result["tabs"]?.array else {
          reply(request.id, c, result: result)
          return
        }
        memory(tabs.compactMap { $0["asleep"] == false ? $0["id"]?.string : nil }) { [weak self, weak c] readings in
          guard let self, let c else { return }
          let rows: [JSONValue] = tabs.map { tab in
            guard var row = tab.object, let id = row["id"]?.string, let bytes = readings[id] else { return tab }
            row["bytes"] = .number(bytes)
            return .object(row)
          }
          self.reply(request.id, c, result: ["tabs": .array(rows), "blockedProfiles": JSONValue(blocked)])
        }
      case .bug(let window):
        guard let url = bugURL(window) else { throw ControlRefusal.denied }
        reply(request.id, c, result: ["url": .string(url)])
      case .bookmarks:
        guard workspace()?.state == snapshot else { throw ControlRefusal.denied }
        let result = try plan.bookmarks(allowed: c.allowed)
        reply(request.id, c, result: result)
      case .downloads:
        let readOnly = snapshot.profiles.values.filter {
          policy.level(client: client, profile: $0, incognito: false) < .act
        }.map { snapshot.engineProfile($0.id) }
        reply(request.id, c, result: plan.downloads(readOnlyEngines: Set(readOnly), canOpen: localClient))
      case .download(let action, let item):
        guard let store = workspace() else { throw ControlRefusal.denied }
        if action == .open || action == .reveal {
          try store.sequence {
            guard store.state == snapshot, c.allowed(), downloadFile?(action, item) == true else { throw ControlRefusal.denied }
          }
          reply(request.id, c, result: ["success": true, "id": .string(item.id)])
          return
        }
        guard let download else { throw ControlRefusal.denied }
        try store.sequence {
          guard store.state == snapshot, c.allowed() else { throw ControlRefusal.denied }
          download(action, item.id)
        }
        confirmDownload(item, action, request.id, c)
      case .preview:
        let scripts = ScriptApproval(root: grants.file.deletingLastPathComponent())
        if handler == .scripts_list {
          let receipt = plan.receipt
          Task { @MainActor [weak self, weak c] in
            let needsInstall = await Task.detached { scripts.needsInstall() }.value
            guard let self, let c, c.allowed() else { return }
            var result = receipt
            result["needsInstall"] = .bool(needsInstall)
            self.reply(request.id, c, result: .object(result))
          }
        } else if (handler == .scripts_install || handler == .scripts_uninstall) && !request.arguments.isEmpty {
          guard let stage = request.arguments["stage"]?.string, let digest = request.arguments["digest"]?.string,
            let generation = request.arguments["generation"]?.int else { throw ControlRefusal.invalid_arguments }
          let removing = handler == .scripts_uninstall
          let installing = request.arguments["installing"]?.string
          let receipt = plan.receipt
          Task { @MainActor [weak self, weak c] in
            let approval = await Task.detached {
              try? scripts.check(stage: stage, generation: generation, digest: digest, removing: removing, installing: installing)
            }.value
            guard let self, let c, c.allowed() else { return }
            var result = receipt
            if let approval, (try? scripts.save(approval)) != nil {
              result["approved"] = .string(digest)
            } else {
              result = ["success": false, "refused": .string(ScriptApproval.refusal)]
            }
            self.reply(request.id, c, result: .object(result))
          }
        } else {
          if handler == .scripts_install {
            plan.receipt["approvedIDs"] = JSONValue(scripts.approvedIDs)
          } else if handler == .scripts_uninstall {
            plan.receipt["hasScripts"] = .bool(scripts.hasScripts)
          }
          reply(request.id, c, result: .object(plan.receipt))
        }
      case .sleep(let ids):
        guard let sleep = HeavyTabs.controlSleep else { fail(.denied); return }
        Task { @MainActor [weak self, weak c] in
          guard let self, let c else { return }
          var slept = [String]()
          for id in ids {
            guard c.allowed(), let tab = self.state()?.tabs[id], tab.profileId == snapshot.tabs[id]?.profileId,
              tab.windowId == snapshot.tabs[id]?.windowId, tab.lastActiveAt == snapshot.tabs[id]?.lastActiveAt else { continue }
            let allowed: @MainActor () -> Bool = {
              guard c.allowed(), let live = self.state(), let current = live.tabs[id] else { return false }
              if handler == .sleep_tab { return true }
              return current.url == snapshot.tabs[id]?.url && current.windowId == tab.windowId &&
                current.profileId == tab.profileId && current.lastActiveAt == tab.lastActiveAt &&
                live.windows[tab.windowId]?.activeTabIds[tab.profileId] != id && !live.inPinnedContainer(id)
            }
            if allowed(), await sleep(id, allowed) { slept.append(id) }
          }
          if handler == .sleep_tab && slept.isEmpty { self.reply(request.id, c, error: .denied); return }
          var result = plan.receipt
          result["ids"] = JSONValue(slept)
          self.reply(request.id, c, result: .object(result))
        }
      case .menu(let name, let window):
        guard let store = workspace(), store.state == snapshot, !store.memory.closingWindows.contains(window),
          c.allowed() else { fail(.not_found); return }
        if plan.focusBeforeMenu, let focus = plan.focus { changed(snapshot, snapshot, focus) }
        guard c.allowed(), performMenu(name, window) else { fail(.not_found); return }
        if !plan.focusBeforeMenu, let focus = plan.focus { changed(snapshot, store.state, focus) }
        reply(request.id, c, result: .object(plan.receipt))
      case .reload(let id):
        guard reload(id, request.arguments["bypass_cache"] == true) else { fail(.no_page); return }
        reply(request.id, c, result: ["success": true, "id": .string(id)])
      case .sidebar(let args):
        guard let store = workspace(), store.state == snapshot else { fail(.denied); return }
        var result = try store.sequence {
          guard store.state == snapshot, c.allowed() else { throw ControlRefusal.denied }
          return try store.cliSidebar(args).object ?? [:]
        }
        for (key, value) in plan.receipt where result[key] == nil { result[key] = value }
        result["success"] = true
        if result["dryRun"] != true { changed(snapshot, store.state, nil) }
        reply(request.id, c, result: .object(result))
      case .commands(let commands, let knownID):
        guard let store = workspace(), store.state == snapshot else { fail(.denied); return }
        if handler == .config_set, SettingsWrites.directStore !== store { throw ControlRefusal.denied }
        let commit = try store.sequence {
          guard store.state == snapshot, c.allowed() else { throw ControlRefusal.denied }
          return try store.dispatch(commands)
        }
        var result = plan.receipt
        let created = commit.result?.string
        let id = plan.opensWindowForTab ? created.flatMap { store.state.activeTabId($0) } : knownID ?? created
        if plan.opensWindowForTab { plan.focus = created }
        if let id, request.arguments["private"] != true { result["id"] = .string(id) }
        if handler != .config_set {
          changed(snapshot, store.state, plan.focusCreatedWindow ? id : plan.focus)
        }
        reply(request.id, c, result: .object(result))
      }
    } catch let error as ControlMenuError {
      reply(request.id, c, error: error.code, commands: error.names, reason: error.reason)
    } catch { fail(error as? ControlRefusal ?? .not_found) }
  }

  private func confirmDownload(_ item: Download, _ action: DownloadAction, _ requestID: String, _ c: Connection) {
    Task { @MainActor [weak self, weak c] in
      for _ in 0..<100 {
        guard let self, let c, c.allowed() else { return }
        guard let current = self.state()?.downloads.first(where: { $0.id == item.id }),
          !current.isPrivate, current.profile == item.profile, current.startTime == item.startTime else {
          self.reply(requestID, c, error: .not_found)
          return
        }
        let confirmed = action == .cancel ? current.state == "cancelled" :
          current.isDownloading && current.paused == (action == .pause)
        if confirmed {
          self.reply(requestID, c, result: ["success": true, "id": .string(item.id)])
          return
        }
        if !current.isDownloading { break }
        try? await Task.sleep(for: .milliseconds(50))
      }
      if let c { self?.reply(requestID, c, error: .denied) }
    }
  }

  private func diagnose(_ page: ControlPage, _ request: ControlWire.Request, _ c: Connection, level: AgentAccess,
    authorizedState: @escaping @MainActor (Bool) -> BrowserState?) throws {
    guard level == .developer, request.access == .developer else { throw ControlRefusal.denied }
    guard let initial = toolTarget(page.id, page.window, page.profile), initial.current() else { throw ControlRefusal.no_page }
    let reloading = request.arguments["reload"] == true
    let lease = c.beginWork(tabId: page.id, cancel: cancelTool)
    c.allowed = { authorizedState(!reloading) != nil && (reloading || initial.current()) }

    @MainActor func measure(_ target: ToolTarget) {
      guard c.working, c.allowed(), target.current() else { closeConnection(c); return }
      c.allowed = { authorizedState(!reloading) != nil && target.current() }
      let now = DispatchTime.now()
      guard now < c.deadline else { closeConnection(c); return }
      let remaining = Int((c.deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000)
      let recording = request.command == "heap_snapshot" || request.command == "cpu_profile"
      let reading = request.command == "page_memory"
      var probe: JSONObject = [:]
      if recording {
        do {
          let file = try RecordingFile(in: directory)
          c.recording = file
          probe["descriptor"] = JSONValue(Int(file.fd))
          if request.command == "cpu_profile" { probe["seconds"] = request.arguments["seconds"] ?? 3 }
        } catch {
          c.endWork(lease)
          reply(request.id, c, error: .recording_failed)
          return
        }
      } else if !reading {
        probe["expression"] = .string(PageDiagnostics.expression(request))
      }
      let operation = recording || reading ? request.command : "evaluate"
      target.run(operation, probe, level, lease, remaining, c.allowed) { [weak self, weak c] raw in
        guard let self, let c, c.working else { return }
        guard c.allowed() else { self.closeConnection(c); return }
        @MainActor func finish(_ build: () throws -> JSONValue) {
          guard c.endWork(lease) else { return }
          guard c.allowed() else { self.closeConnection(c); return }
          do {
            let value = try build()
            let result = try self.wire.toolResult(value.text(), for: request)
            if recording {
              guard let file = c.recording, file.complete else { throw ControlRefusal.recording_failed }
              c.sendRecording = c.client == "terminal"
            }
            self.reply(request.id, c, result: result)
          } catch {
            self.reply(request.id, c, error: error as? ControlRefusal ?? .page_error)
          }
        }
        if reading {
          self.memory([page.id]) { readings in
            finish { try PageDiagnostics.memory(raw, bytes: readings[page.id], baseline: request.arguments["baseline_bytes"]?.int) }
          }
        } else {
          finish {
            if recording { return try self.wire.toolResult(raw, for: request) }
            let response = try self.wire.toolResult(raw, for: request, evaluating: true)
            guard let value = response["value"], value["summary"]?.string != nil, value["error"] == nil,
              (value["artifact"] != nil) == (request.arguments["artifact"] == true),
              value["artifact"] == nil || value["artifact"]?["traceEvents"]?.array != nil else { throw ControlRefusal.page_error }
            return value
          }
        }
      }
    }

    if reloading {
      guard c.allowed(), reload(page.id, false) else { c.endWork(lease); throw ControlRefusal.no_page }
      @MainActor func poll() {
        guard c.working else { return }
        guard let live = authorizedState(false) else { closeConnection(c); return }
        if DispatchTime.now() + .seconds(2) >= c.deadline {
          c.endWork(lease)
          reply(request.id, c, error: .timeout)
        } else if !initial.current(), live.live[page.id]?.isLoading == false,
          let next = toolTarget(page.id, page.window, page.profile), next.current() {
          c.allowed = { authorizedState(false) != nil && next.current() }
          DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500)) { measure(next) }
        } else {
          DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { poll() }
        }
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { poll() }
    } else if request.command == "performance" {
      DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(request.arguments["seconds"]?.int ?? 3)) { measure(initial) }
    } else {
      measure(initial)
    }
  }

  private func startWait(_ page: ControlPage, _ request: ControlWire.Request, _ c: Connection, level: AgentAccess,
    authorizedState: @escaping @MainActor (Bool) -> BrowserState?) throws {
    let args = request.arguments
    let deadline = min(c.deadline, DispatchTime.now() + .milliseconds(args["timeout_ms"]?.int ?? 5000))
    let selector = args["present"] ?? args["visible"]
    let timeout: ControlRefusal
    let target: ToolTarget?
    let probe: JSONObject
    let isolated = AgentSelector.extended(selector)
    if let selector {
      guard request.access == .developer, level == .developer else { throw ControlRefusal.denied }
      guard let binding = toolTarget(page.id, page.window, page.profile) else { throw ControlRefusal.not_found }
      target = binding
      c.allowed = { authorizedState(true) != nil && binding.current() }
      timeout = args["visible"] != nil ? .wait_visible : .wait_present
      if isolated {
        probe = ["selector": selector, "visible": .bool(args["visible"] != nil)]
      } else if args["visible"] != nil {
        probe = ["expression": .string("""
          Array.from(document.querySelectorAll(\(selector.text()))).some(e => {
            const r = e.getBoundingClientRect()
            return r.width > 0 && r.height > 0 && e.checkVisibility({opacityProperty:true,visibilityProperty:true})
          }) === true
          """)]
      } else {
        probe = ["expression": .string("document.querySelector(\(selector.text())) !== null")]
      }
    } else {
      target = nil
      probe = [:]
      timeout = args["url"] == nil ? .wait_load : .wait_url
      c.allowed = { authorizedState(false) != nil }
    }
    let lease = c.beginWork(tabId: page.id, cancel: target == nil ? nil : cancelTool)
    @MainActor func finish(_ error: ControlRefusal? = nil, matches: JSONValue? = nil) {
      guard c.endWork(lease) else { return }
      guard c.allowed() else { closeConnection(c); return }
      if DispatchTime.now() >= deadline || error == .timeout {
        reply(request.id, c, error: timeout)
      } else if let error {
        reply(request.id, c, error: error, matches: matches)
      } else {
        reply(request.id, c, result: ["success": true])
      }
    }
    @MainActor func poll() {
      guard c.working else { return }
      guard let state = authorizedState(target != nil), target?.current() != false else { closeConnection(c); return }
      let now = DispatchTime.now()
      guard now < deadline else { finish(timeout); return }
      @MainActor func checked(_ matched: Bool) {
        if matched { finish() }
        else { DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { poll() } }
      }
      guard let target else {
        if let url = args["url"]?.string {
          checked(state.tabs[page.id]?.url.utf8.elementsEqual(url.utf8) == true)
        } else {
          checked(state.live[page.id]?.isLoading == false)
        }
        return
      }
      let remaining = max(1, Int((deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000))
      target.run(isolated ? "probe_element" : "evaluate", probe, level, lease, min(remaining, 1500), c.allowed) { raw in
        guard c.working else { return }
        guard c.allowed() else { self.closeConnection(c); return }
        do {
          let result = try self.wire.toolResult(raw, for: request, evaluating: true)
          guard let matched = result["value"]?.bool else { finish(.denied); return }
          checked(matched)
        } catch ControlRefusal.timeout where remaining > 1500 { finish(.busy) }
        catch let conflict as AmbiguousElements { finish(.ambiguous, matches: conflict.matches) }
        catch { finish(error as? ControlRefusal ?? .denied) }
      }
    }
    DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self, weak c] in
      guard let self, let c, c.endWork(lease) else { return }
      self.reply(request.id, c, error: timeout)
    }
    poll()
  }

  static func appendArguments(_ args: JSONObject) throws -> JSONObject {
    guard let selector = args["selector"], let text = args["text"] else { throw ControlRefusal.invalid_arguments }
    let arguments: JSONObject = ["selector": selector, "text": text, "position": "end"]
    guard JSONValue.object(arguments).text().utf8.count <= 16384 else { throw ControlRefusal.too_large }
    return arguments
  }

  private func serveTool(_ page: ControlPage, _ request: ControlWire.Request, _ c: Connection, level: AgentAccess,
    permitted: @escaping @MainActor (Bool) -> Bool) throws {
    let protectedPicture = request.command == "screenshot_tab"
    guard let target = toolTarget(page.id, page.window, page.profile) else {
      throw protectedPicture ? ControlRefusal.unsafe_capture : ControlRefusal.not_found
    }
    let approved: @MainActor () -> Bool = { permitted(true) && target.current() }
    guard approved() else { closeConnection(c); return }
    c.allowed = { request.access == .act ? permitted(false) : approved() }
    var arguments = request.arguments
    arguments["target_id"] = nil
    let append = request.command == "type_text" && arguments["append"] == true
    if request.command == "type_text" { arguments["append"] = nil }
    if append {
      guard request.access == .developer, level == .developer else { throw ControlRefusal.denied }
      arguments = try Self.appendArguments(arguments)
    }
    let lease = c.beginWork(tabId: page.id, cancel: cancelTool)
    let now = DispatchTime.now().uptimeNanoseconds
    guard c.deadline.uptimeNanoseconds > now else { closeConnection(c); return }
    let remaining = Int((c.deadline.uptimeNanoseconds - now) / 1_000_000)
    guard remaining > 0 else { closeConnection(c); return }
    if protectedPicture { arguments = [:] }
    target.run(protectedPicture ? "protected_viewport" : request.command, arguments, level, lease, remaining, approved) { [weak self, weak c] raw in
      guard let self, let c, self.connections[c.fd] === c, c.endWork(lease) else { return }
      guard c.allowed() else { self.closeConnection(c); return }
      do {
        self.reply(request.id, c, result: try self.wire.toolResult(raw, for: request))
      } catch let conflict as AmbiguousElements {
        c.allowed = approved
        self.reply(request.id, c, error: .ambiguous, matches: conflict.matches)
      } catch {
        let reason = error as? ControlRefusal ?? .denied
        self.reply(request.id, c, error: protectedPicture && reason == .denied ? .unsafe_capture : reason)
      }
    }
  }

  private func serve(_ page: ControlPage, _ request: ControlWire.Request, _ c: Connection, owner: Bool) {
    let address = controlAddress(page.url, owner: owner)
    guard address.unicodeScalars.count <= 8192 else { reply(request.id, c, error: .too_large); return }
    switch request.command {
    case "current_url": reply(request.id, c, result: ["url": .string(address)])
    case "screenshot_tab":
      let lease = c.beginWork(tabId: page.id)
      developerPicture(page.id) { [weak self, weak c] data in
        guard let self, let c, self.connections[c.fd] === c, c.endWork(lease) else { return }
        guard c.allowed() else { self.closeConnection(c); return }
        guard let data else { self.reply(request.id, c, error: .no_page); return }
        guard data.count <= 2097152 else { self.reply(request.id, c, error: .too_large); return }
        self.reply(request.id, c, result: ["mimeType": "image/png", "data": .string(data.base64EncodedString())])
      }
    default:
      let permitted = c.allowed
      let read = TextRequest(tabId: page.id, permitted: permitted)
      c.allowed = { permitted() && read.documentCurrent() }
      let lease = c.beginWork(tabId: page.id, cancel: { _ in read.cancel() })
      text(read) { [weak self, weak c] value in
        guard let self, let c, self.connections[c.fd] === c, c.endWork(lease) else { return }
        guard let value else { self.reply(request.id, c, error: .no_page); return }
        let prefix = value.utf8.prefix(Self.textLimit)
        var end = prefix.endIndex
        while end != value.endIndex && value.utf8[end] & 0xc0 == 0x80 { end = value.utf8.index(before: end) }
        let text = String(decoding: value.utf8[..<end], as: UTF8.self)
        var result: JSONObject = ["text": .string(text), "truncated": .bool(end != value.endIndex)]
        if request.command == "read_tab" {
          result["url"] = .string(address)
          result["title"] = .string(String((self.state()?.tabs[page.id]?.title ?? "").unicodeScalars.prefix(4096)))
        }
        self.reply(request.id, c, result: .object(result))
      }
    }
  }

  private func sampleCPU(_ id: String, _ c: Connection, tabs: [JSONValue], ids: [String], blocked: Int) {
    let clock = ResourceClock.now()
    cpu(ids) { [weak self, weak c] first in
      DispatchQueue.main.asyncAfter(deadline: .now() + (ids.isEmpty ? 0 : 1)) { [weak self, weak c] in
        guard let self, let c, c.allowed() else { return }
        self.cpu(ids) { [weak self, weak c] last in
          guard let self, let c else { return }
          let valid = ResourceClock.now().seconds(since: clock) != nil
          var rows: [JSONValue] = tabs.map { tab in
            guard var row = tab.object, let key = row["id"]?.string else { return tab }
            let percent = valid ? last[key]?.percent(since: first[key]) : nil
            row["cpuPercent"] = percent.map(JSONValue.number) ?? .null
            return .object(row)
          }
          rows.sort { ($0["cpuPercent"]?.number ?? -1) > ($1["cpuPercent"]?.number ?? -1) }
          self.reply(id, c, result: ["tabs": .array(rows), "blockedProfiles": JSONValue(blocked)])
        }
      }
    }
  }

  private func reply(_ id: String, _ c: Connection, result: JSONValue? = nil, error: ControlRefusal? = nil, matches: JSONValue? = nil, commands: [String]? = nil, reason: String? = nil) {
    var body: JSONObject = ["version": 1, "id": .string(id)]
    if let matches { body["error"] = ["code": "ambiguous", "matches": matches] }
    else if let error, let reason { body["error"] = ["code": .string(error.rawValue), "reason": .string(reason)] }
    else if let error, let commands { body["error"] = ["code": .string(error.rawValue), "commands": JSONValue(commands)] }
    else if let error { body["error"] = ["code": .string(error.rawValue)] }
    else { body["result"] = result }
    let data = Data(JSONValue.object(body).text().utf8)
    guard data.count <= wire.responseLimit else {
      if error == nil { reply(id, c, error: .too_large) } else { closeConnection(c) }
      return
    }
    c.buffer = withUnsafeBytes(of: UInt32(data.count).bigEndian) { Data($0) }
    c.buffer.append(data)
    flush(c)
  }

  private func flush(_ c: Connection) {
    guard connections[c.fd] === c else { return }
    guard DispatchTime.now() < c.deadline, c.allowed() else { closeConnection(c); return }
    if c.sendRecording, let file = c.recording {
      file.send(c.buffer, to: c.fd)
      closeConnection(c)
      return
    }
    let n = c.buffer.withUnsafeBytes { write(c.fd, $0.baseAddress, $0.count) }
    if n > 0 { c.buffer.removeFirst(n) }
    else if errno != EAGAIN && errno != EINTR { closeConnection(c); return }
    if c.buffer.isEmpty { closeConnection(c); return }
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(10)) { [weak self, weak c] in
      if let c { self?.flush(c) }
    }
  }
}
