import AppKit
import SolaraModel
import SolaraShell
import SolaraStore
import SolaraUI

@MainActor
enum NativePinnedPageCommands {
  static let changed = Notification.Name("SolaraPinnedPagePresentationChanged")
  private static var listener: Int?
  private static var lifecycle: Int?
  private static var subscribedStore: Store?
  private static var serial = 0
  private static var interactions = PinnedPageCommand.Interactions()
  private static var latest: [String: Int] = [:]
  private static var families: [String: Int] = [:]
  private static var pictures: [String: String] = [:]
  private static var bridges: [String: (copy: String, uri: String)] = [:]
  private static var painted: [String: (request: Int, paint: () -> Void)] = [:]
  private static var arrivals: [String: (request: Int, deliver: () -> Void)] = [:]
  private static var committing = false
  #if DEBUG
  static var paintDelays: [String: TimeInterval] = [:]
  static var pausedArrivals: Set<String> = []

  static func pauseArrival(_ tabId: String, paused: Bool) {
    if paused { pausedArrivals.insert(tabId) }
    else {
      pausedArrivals.remove(tabId)
      arrivals[tabId]?.deliver()
    }
  }
  #endif

  static func start() {
    guard lifecycle == nil else { return }
    lifecycle = NativeStoreHandle.subscribeLifecycle { bindStore() }
    PageIssuer.lifecycleObservers.append { issuer, binding, event, _ in
      guard event == "onReady", issuer.store === subscribedStore, let arrival = arrivals[binding.tabId] else { return }
      issuer.afterIngress { arrival.deliver() }
    }
  }

  private static func bindStore() {
    let store = NativeStoreHandle.ownsWorkspace ? NativeStoreHandle.store : nil
    guard store !== subscribedStore else { return }
    if let listener { subscribedStore?.unsubscribe(listener) }
    listener = nil
    subscribedStore = store
    serial += 1
    interactions = PinnedPageCommand.Interactions(state: store?.state)
    latest.removeAll()
    families.removeAll()
    pictures.removeAll()
    bridges.removeAll()
    painted.removeAll()
    arrivals.removeAll()
    publish()
    guard let store else { return }
    listener = store.subscribe { [weak store] commit in
      let deliver: @MainActor () -> Void = {
        guard let store, subscribedStore === store, NativeStoreHandle.ownsWorkspace else { return }
        receive(commit.state)
        for effect in commit.effects {
          if case .pinHandoff(let id) = effect { request("handOffPin", tabId: id) }
        }
      }
      if Thread.isMainThread { MainActor.assumeIsolated { deliver() } }
      else { Task { @MainActor in deliver() } }
    }
    #if DEBUG
    FocusMoves.trace("pinHandoff listening")
    #endif
  }

  private static func receive(_ state: BrowserState) {
    interactions.receive(state, committing: committing)
    pictures = pictures.filter { state.sharedPageHolder($0.key) != nil }
    bridges = bridges.filter { state.windows[$0.key] != nil && state.tabs[$0.value.copy] != nil }
    publish()
  }

  static func presentation(windowId: String, tabId: String) -> [String: Any]? {
    guard let state = NativeStoreHandle.store?.state, state.tabs[tabId]?.windowId == windowId else { return nil }
    let dark = WindowHost.contentView(windowId)?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    guard let value = PinnedPageCommand.presentation(tabId: tabId, state: state, token: painted[windowId]?.request ?? serial,
      picture: pictures[tabId], bridge: bridges[windowId], dark: dark) else { return nil }
    return PageValue(json: .object(value)).foundation as? [String: Any]
  }

  static func presentations(windowId: String) -> [String: [String: Any]] {
    guard let state = NativeStoreHandle.store?.state else { return [:] }
    return Dictionary(uniqueKeysWithValues: state.tabs.values.filter { $0.windowId == windowId }.compactMap { tab in
      presentation(windowId: windowId, tabId: tab.id).map { (tab.id, $0) }
    })
  }

  static func didPaint(windowId: String, tabId: String, copyId: String, token: Int) {
    guard painted[windowId]?.request == token, bridges[windowId]?.copy == copyId,
      NativeStoreHandle.store?.state.sharedPageHolder(copyId)?.id == tabId else { return }
    painted[windowId]?.paint()
  }
  private static func publish() {
    NativeSplitChrome.refreshPinnedPages()
    NotificationCenter.default.post(name: changed, object: nil)
  }

  static func available(windowId: String?) -> Bool {
    guard let store = NativeStoreHandle.store else { return false }
    let route = CommandRoute.resolve("returnToPinnedUrl", windowId: windowId, state: store.state, closing: store.memory.closingWindows)
    guard let id = route.tabId, let tab = store.state.tabs[id], let home = tab.pinnedUrl, !home.isEmpty else { return false }
    return !tab.url.isEmpty && !samePage(tab.url, home)
  }

  static func perform(_ command: String, arg: String?, windowId: String?) -> Bool {
    let history = ["back", "forward", "historyOffset", "historyItem"].contains(command)
    guard NativeStoreHandle.ownsWorkspace, let store = NativeStoreHandle.store else { return !history }
    let route = CommandRoute.resolve(command, windowId: windowId, state: store.state, closing: store.memory.closingWindows)
    let options = arg.flatMap { try? JSONValue.parse($0) }
    guard let id = options?["tabId"]?.string ?? route.tabId, let tab = store.state.tabs[id],
      windowId == nil || tab.windowId == windowId, !NativeStoreHandle.frozen,
      !store.memory.closingWindows.contains(tab.windowId) else { return true }
    if history {
      let holder = store.state.sharedPageHolder(id)?.id
      if let document = options?["document"]?.string,
        PageIssuer.shared?.commandReceipt(tabId: holder ?? id).map({ "\(NativeStoreHandle.ownershipGeneration):\($0)" }) != document { return true }
      if command == "historyOffset" || command == "historyItem" {
        if let offset = options?["offset"]?.int {
          NativeWorkspaceCommands.selectHistory(tabId: id, offset: offset, newTab: options?["newTab"]?.bool == true, store: store)
        }
        return true
      }
      let direction: PageMenuHistory = command == "back" ? .back : .forward
      let facts = store.menuHistoryFacts(holder ?? id)
      if facts.newTabShown || holder == nil || (direction == .back && facts.backToNewTab &&
        store.state.live[holder ?? id]?.canGoBack != true && !NativeEngineCommands.hasBack(holder ?? id)) {
        if !NativeWorkspaceCommands.performHistory(direction, tabId: id, store: store) {
          NativeWorkspaceCommands.presentHistory(direction, tabId: id, store: store)
        }
        return true
      }
    }
    request(command, tabId: id, offset: options?["offset"]?.int)
    return true
  }

  static func request(_ command: String, tabId: String, offset: Int? = nil, then: ((String) -> Void)? = nil) {
    guard NativeStoreHandle.ownsWorkspace, let store = NativeStoreHandle.store,
      !NativeStoreHandle.frozen, let plan = PinnedPageCommand.plan(command, tabId: tabId, state: store.state, offset: offset), let issuer = PageIssuer.shared else {
      #if DEBUG
      FocusMoves.trace("pinHandoff rejected command=\(command) tab=\(tabId) owns=\(NativeStoreHandle.ownsWorkspace) issuer=\(PageIssuer.shared != nil)")
      #endif
      return
    }
    start()
    let source = plan.holder.windowId
    let target = plan.copy.windowId
    let key = "\(plan.copy.profileId)\u{1}\(plan.copy.pinKeyOrId)"
    serial += 1
    let request = serial
    #if DEBUG
    FocusMoves.trace("pinHandoff \(request) command=\(command) copy=\(plan.copy.id) holder=\(plan.holder.id) source=\(source) target=\(target) moving=\(plan.moving)")
    #endif
    latest[target] = request
    families[key] = request
    let ownership = NativeStoreHandle.ownershipGeneration
    let intent = interactions[target]
    let selected = store.state.activeTabId(target)
    let profile = store.state.windows[target]?.profileId
    let gate = PinnedPageCommand.Gate(request: request, interaction: intent, ownership: ownership, deadline: Date().timeIntervalSince1970 + 3)
    guard let workspaceEpoch = WindowHost.workspaceActivationEpoch,
      let sourceWindow = WindowHost.contentView(source)?.window,
      let targetWindow = WindowHost.contentView(target)?.window else { return }
    let sourcePlacement = store.pagePlacementRevision(plan.holder.id)
    let targetSelection = store.workspaceActivationStamp(target)
    let sourceSelection = store.workspaceActivationStamp(source)
    let sourceFocus = WindowHost.commandFocusEpoch(sourceWindow)
    let targetFocus = WindowHost.commandFocusEpoch(targetWindow)
    let sourcePeek = store.state.peeks[source]
    let targetPeek = store.state.peeks[target]
    let captured: (identity: PageIdentity, view: NSView?, document: Int)? = issuer.store.sequence {
      guard let binding = issuer.binding(tabId: plan.holder.id), issuer.ensurePageEstablished(binding), issuer.isCurrent(binding) else { return nil }
      return (binding.identity, issuer.nativePage(binding) as? NSView, binding.documentRevision)
    }
    func current() -> Bool {
      let bindingCurrent = captured == nil || issuer.store.sequence {
        guard let captured, let binding = issuer.binding(identity: captured.identity), issuer.isCurrent(binding),
          binding.documentRevision == captured.document else { return false }
        return captured.view == nil || issuer.nativePage(binding) === captured.view
      }
      let allowed = NativeStoreHandle.ownsWorkspace && !NativeStoreHandle.frozen && NativeStoreHandle.store === store &&
        PageIssuer.shared === issuer && families[key] == request
        && WindowHost.workspaceActivationEpoch == workspaceEpoch
        && WindowHost.contentView(source)?.window === sourceWindow && WindowHost.contentView(target)?.window === targetWindow
        && store.pagePlacementRevision(plan.holder.id) == sourcePlacement
        && store.workspaceActivationStamp(source) == sourceSelection && store.workspaceActivationStamp(target) == targetSelection
        && WindowHost.commandFocusEpoch(sourceWindow) == sourceFocus && WindowHost.commandFocusEpoch(targetWindow) == targetFocus
        && store.state.peeks[source] == sourcePeek && store.state.peeks[target] == targetPeek
        && gate.allows(request: latest[target] ?? -1, interaction: interactions[target], ownership: NativeStoreHandle.ownershipGeneration, now: Date().timeIntervalSince1970)
        && store.state.activeTabId(target) == selected && store.state.windows[target]?.profileId == profile && plan.current(store.state)
        && !store.memory.closingWindows.contains(target) && !store.memory.closingWindows.contains(source)
        && bindingCurrent
      #if DEBUG
      if !allowed {
        FocusMoves.trace("pinHandoff \(request) stale owns=\(NativeStoreHandle.ownsWorkspace) binding=\(bindingCurrent) plan=\(plan.current(store.state)) intent=\(intent)/\(interactions[target]) selected=\(selected ?? "nil")/\(store.state.activeTabId(target) ?? "nil") latest=\(latest[target] ?? -1) family=\(families[key] ?? -1)")
      }
      #endif
      return allowed
    }
    var finished = false
    func finish(_ uri: String?) {
      guard !finished else { return }
      finished = true
      guard current() else { return }
      #if DEBUG
      FocusMoves.trace("pinHandoff \(request) captured image=\(uri != nil)")
      #endif
      if let uri { pictures[plan.copy.id] = uri }
      func commit() {
        func removeBridge() {
          guard painted[source]?.request == request else { return }
          painted[source] = nil
          bridges[source] = nil
          publish()
        }
        guard current() else { removeBridge(); return }
        committing = true
        defer { committing = false; removeBridge() }
        do {
          guard try gate.perform(request: latest[target] ?? -1, interaction: interactions[target],
            ownership: NativeStoreHandle.ownershipGeneration, now: Date().timeIntervalSince1970, {
              if plan.moving || command == "handOffPin" { try store.dispatch(Command("handOffPin", [.string(plan.copy.id)]), origin: .native) }
            }) else { return }
          #if DEBUG
          FocusMoves.trace("pinHandoff \(request) committed holderWindow=\(store.state.tabs[plan.holder.id]?.windowId ?? "nil")")
          #endif
          if plan.home { try store.dispatch(Command("returnToPinnedUrl", [.string(plan.holder.id)]), origin: .native) }
          interactions.receive(store.state, committing: true)
          FrameUpdates.flush()
          guard let action = plan.page else { then?(plan.holder.id); return }
          let navigation = store.state.tabs[plan.holder.id]?.navigation
          let arrivalIntent = interactions[target]
          let arrivalSelection = store.workspaceActivationStamp(target)
          let arrivalPlacement = store.pagePlacementRevision(plan.holder.id)
          let arrivalFocus = WindowHost.commandFocusEpoch(targetWindow)
          var completed = false
          var observer: UUID?
          func arrive() {
            #if DEBUG
            if pausedArrivals.contains(plan.holder.id) { return }
            #endif
            guard !completed, NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen, NativeStoreHandle.store === store,
              PageIssuer.shared === issuer, WindowHost.workspaceActivationEpoch == workspaceEpoch,
              WindowHost.contentView(target)?.window === targetWindow,
              !store.memory.closingWindows.contains(target), store.state.windows[target]?.profileId == profile,
              store.state.peeks[target] == targetPeek, store.workspaceActivationStamp(target) == arrivalSelection,
              store.pagePlacementRevision(plan.holder.id) == arrivalPlacement,
              WindowHost.commandFocusEpoch(targetWindow) == arrivalFocus,
              NativeStoreHandle.ownershipGeneration == ownership, families[key] == request, latest[target] == request,
              interactions[target] == arrivalIntent, Date().timeIntervalSince1970 < gate.deadline,
              (!plan.moving || store.state.activeTabId(target) == plan.holder.id), store.state.tabs[plan.holder.id]?.windowId == target,
              store.state.tabs[plan.holder.id]?.navigation == navigation, store.state.tabs[plan.holder.id]?.pageIn?.isEmpty != false else { return }
            issuer.store.sequence {
              guard let binding = issuer.binding(tabId: plan.holder.id), issuer.ensurePageEstablished(binding), issuer.isCurrent(binding),
                store.pageFacts(plan.holder.id)?.ready != nil,
                captured.map({ binding.documentRevision == $0.document }) != false,
                let physical = issuer.nativePage(binding) as? NSView, physical.window === targetWindow,
                issuer.isPlaced(binding, in: target, pooledWindow: TabPoolHost.shared.placedWindow(for: binding)) else { return }
              if plan.moving {
                guard captured?.view === physical else { return }
              } else if let captured, binding.identity != captured.identity { return }
              completed = true
              #if DEBUG
              FocusMoves.trace("pinHandoff \(request) arrival command=\(command) holder=\(plan.holder.id)")
              #endif
              if let observer { issuer.registry.removeObserver(observer) }
              if arrivals[plan.holder.id]?.request == request { arrivals[plan.holder.id] = nil }
              if command == "back" && store.state.live[plan.holder.id]?.canGoBack != true,
                NativeEngineCommands.hasBack(plan.holder.id) {
                NativeEngineCommands.request(tabId: plan.holder.id, action: "back", options: [:]) { _ in }
              } else {
                issuer.issueInScope(tabId: plan.holder.id, identity: binding.identity, command: action) { _ in }
              }
            }
          }
          arrivals[plan.holder.id] = (request, arrive)
          observer = issuer.registry.observe { _ in arrive() }
          TabPoolHost.shared.afterPlacement { arrive() }
          arrive()
          DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            #if DEBUG
            if !completed { FocusMoves.trace("pinHandoff \(request) arrival expired holder=\(plan.holder.id) target=\(target) actual=\(store.state.tabs[plan.holder.id]?.windowId ?? "nil") ready=\(store.pageFacts(plan.holder.id)?.ready != nil)") }
            #endif
            completed = true
            if let observer { issuer.registry.removeObserver(observer) }
            if arrivals[plan.holder.id]?.request == request { arrivals[plan.holder.id] = nil }
          }
        } catch { NSLog("[commands] pinned page failed: %@", String(describing: error)) }
      }
      if plan.moving, let uri, store.state.activeTabId(source) == plan.holder.id {
        bridges[source] = (plan.copy.id, uri)
        var committed = false
        let once = {
          guard !committed else { return }
          committed = true
          #if DEBUG
          if let delay = paintDelays.removeValue(forKey: source) {
            FocusMoves.trace("pinHandoff \(request) source paint delayed")
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { commit() }
            return
          }
          #endif
          commit()
        }
        painted[source] = (request, once)
        #if DEBUG
        FocusMoves.trace("pinHandoff \(request) waiting for source paint")
        #endif
        publish()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: once)
      } else { commit() }
    }
    guard plan.moving, let captured else { finish(nil); return }
    issuer.store.sequence {
      issuer.issueInScope(tabId: plan.holder.id, identity: captured.identity, command: .capturePicture(1)) { result in
        let value = try? result.get()
        finish(value?.json["data"]?.string.map { "data:image/jpeg;base64,\($0)" })
      }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { finish(PinnedPageCommand.pictureAfterCaptureTimeout(holder: NativeTabPictures.shared.cache.picture(plan.holder.id).map { "data:image/jpeg;base64,\($0.data)" }, previous: pictures[plan.copy.id])) }
  }
}
