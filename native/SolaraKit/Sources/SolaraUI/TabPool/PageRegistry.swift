import Foundation
import Synchronization
import SolaraModel
import SolaraStore

public typealias PageRegistrationGeneration = UInt64

private let pageRegistrationGenerations = Mutex<PageRegistrationGeneration>(0)

private func nextPageRegistrationGeneration() -> PageRegistrationGeneration {
  pageRegistrationGenerations.withLock { value in
    precondition(value < 9_007_199_254_740_991)
    value += 1
    return value
  }
}

public struct PageRegistration: Equatable, Hashable, Sendable {
  public let tabID: String
  public let registrationGeneration: PageRegistrationGeneration

  public init(tabID: String, registrationGeneration: PageRegistrationGeneration) {
    self.tabID = tabID
    self.registrationGeneration = registrationGeneration
  }
}

public struct PageRuntimeState: Equatable, Sendable {
  public var anyPlaying = false
  public var capturing = false
  public var newTabShown = false
  public var loadProgress = 0.0
  public var fullscreen = false
  public var crashed = false
  public var unresponsive = false

  public init() {}

  mutating func receive(_ event: String, payload: JSONValue) {
    switch event {
    case "onMediaAccess":
      capturing = ["camera", "microphone", "screen"].contains { payload[$0]?.bool == true }
    case "onFullscreen":
      fullscreen = payload["fullscreen"]?.bool == true
    case "onCrashed":
      crashed = true
      unresponsive = false
      fullscreen = false
    case "onDocumentCommitted":
      crashed = false
    case "onUnresponsive":
      unresponsive = true
    case "onResponsive":
      unresponsive = false
    case "onDiscarded":
      self = Self()
    default:
      break
    }
  }
}

public struct PageDescriptor: Equatable, Sendable {
  public let registration: PageRegistration
  public let engine: PageEngine
  public let host: PageHost
  public let nativeTag: Int?
  public let sessionGeneration: String?
  public var runtimeState: PageRuntimeState?
  public var protectionKnown = false
  public var documentRevision: Int?
  public var ready: PageReadyFacts? = nil
  public var navigation: JSONValue? = nil
  public var tabID: String { registration.tabID }
  public var registrationGeneration: PageRegistrationGeneration { registration.registrationGeneration }
}

public enum PageRegistryEvent: Equatable, Sendable {
  case registered(PageDescriptor)
  case retired(PageRegistration)
}

public enum PageRegistryError: Error, Equatable, Sendable, LocalizedError {
  case noPage(String)
  case retired(PageRegistration)
  case unsupported(PageEngine, String)
  case invalidArguments(String, Int)
  case unknownCommand(String)
  case invalidValue
  case failed(String)
  case timedOut(PageRegistration)
  case cancelled(PageRegistration)

  public var code: String {
    switch self {
    case .noPage: "ERR_NO_PAGE"
    case .retired: "ERR_PAGE_RETIRED"
    case .unsupported: "ERR_UNSUPPORTED_COMMAND"
    case .invalidArguments: "ERR_PAGE_ARGS"
    case .unknownCommand: "ERR_PAGE_METHOD"
    case .invalidValue: "ERR_PAGE_VALUE"
    case .failed: "ERR_PAGE_CALL"
    case .timedOut: "ERR_PAGE_TIMEOUT"
    case .cancelled: "ERR_PAGE_CANCELLED"
    }
  }

  public var message: String {
    switch self {
    case .noPage(let id): "No live page for \(id)"
    case .retired(let token): "Page \(token.tabID) registration \(token.registrationGeneration) retired"
    case .unsupported(let engine, let method): "\(engine.rawValue) does not support \(method)"
    case .invalidArguments(let method, let index): "\(method): argument \(index) is missing or invalid"
    case .unknownCommand(let method): "Unknown page method \(method)"
    case .invalidValue: "Invalid page result or non-JSON value"
    case .failed(let message): message
    case .timedOut(let token): "Page \(token.tabID) registration \(token.registrationGeneration) did not reply before its deadline"
    case .cancelled(let token): "Page \(token.tabID) registration \(token.registrationGeneration) call cancelled"
    }
  }

  public var errorDescription: String? { message }
}

@MainActor
public final class PageRegistry {
  public typealias Completion = @MainActor (Result<PageValue, PageRegistryError>) -> Void
  public typealias Perform = @MainActor (PageCommand, @escaping Completion) -> Void
  public typealias CallScope = @MainActor (@MainActor () -> UUID) -> UUID
  public typealias Snapshot = @MainActor (@MainActor () -> [PageDescriptor]) -> [PageDescriptor]
  public typealias Deliver = @MainActor (@escaping @MainActor () -> Void) -> Void
  typealias ScheduleTimeout = @MainActor (Duration, @escaping @MainActor () -> Void) -> (@MainActor () -> Void)
  public static let shared = PageRegistry()

  private struct Entry {
    let descriptor: PageDescriptor
    let perform: Perform
  }

  private struct Pending {
    let registration: PageRegistration
    let resultKind: PageResultKind
    let carriesPageData: Bool
    let completion: Completion
    var cancelDeadline: (@MainActor () -> Void)?
  }

  @MainActor
  private final class AwaitingCall {
    var id: UUID?
  }

  private let timeout: Duration
  private var callScope: CallScope?
  private var captureSnapshot: Snapshot?
  private var deliver: Deliver
  private let scheduleTimeout: ScheduleTimeout
  private var hasRegistered = false
  private var entries: [String: Entry] = [:]
  private var pending: [UUID: Pending] = [:]
  private var pendingOrder: [UUID] = []
  private var observers: [(id: UUID, receive: @MainActor (PageRegistryEvent) -> Void)] = []
  private var deliveries: [@MainActor () -> Void] = []
  private var deliveryPending = false
  private var deliveryID: UUID?
  private var schedulingDelivery = false

  public convenience init(timeout: Duration = .seconds(30), deliver: @escaping Deliver = { $0() }) {
    self.init(timeout: timeout, deliver: deliver, scheduleTimeout: Self.makeTimeout)
  }

  init(timeout: Duration = .seconds(30), deliver: @escaping Deliver = { $0() }, scheduleTimeout: @escaping ScheduleTimeout) {
    precondition(timeout > .zero)
    self.timeout = timeout
    self.deliver = deliver
    self.scheduleTimeout = scheduleTimeout
  }

  isolated deinit {
    for item in pending.values { item.cancelDeadline?() }
  }

  @discardableResult
  public func configureDelivery(_ deliver: @escaping Deliver) -> Bool {
    guard !hasRegistered, deliveries.isEmpty, !deliveryPending, !schedulingDelivery else { return false }
    self.deliver = deliver
    return true
  }

  @discardableResult
  public func configureSnapshot(_ capture: @escaping Snapshot) -> Bool {
    guard !hasRegistered, deliveries.isEmpty, !deliveryPending, !schedulingDelivery else { return false }
    captureSnapshot = capture
    return true
  }

  @discardableResult
  public func configureCallScope(_ scope: @escaping CallScope) -> Bool {
    guard !hasRegistered, deliveries.isEmpty, !deliveryPending, !schedulingDelivery else { return false }
    callScope = scope
    return true
  }

  private static func makeTimeout(_ duration: Duration, _ action: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
    let task = Task { @MainActor in
      do { try await Task.sleep(for: duration) } catch { return }
      action()
    }
    return { task.cancel() }
  }

  public var descriptors: [PageDescriptor] {
    if let captureSnapshot { return captureSnapshot { self.rawDescriptors } }
    return rawDescriptors
  }

  private var rawDescriptors: [PageDescriptor] {
    entries.values.map(\.descriptor).sorted { $0.tabID < $1.tabID }
  }

  var registeredTabIDs: [String] { Array(entries.keys) }

  func descriptor(tabID: String) -> PageDescriptor? {
    guard let registration = entries[tabID]?.descriptor.registration else { return nil }
    return descriptor(registration)
  }

  public func descriptor(_ registration: PageRegistration) -> PageDescriptor? {
    if let captureSnapshot { return captureSnapshot { self.rawDescriptor(registration).map { [$0] } ?? [] }.first }
    return rawDescriptor(registration)
  }

  private func rawDescriptor(_ registration: PageRegistration) -> PageDescriptor? {
    guard let entry = entries[registration.tabID], entry.descriptor.registration == registration else { return nil }
    return entry.descriptor
  }

  @discardableResult
  public func observe(_ observer: @escaping @MainActor (PageRegistryEvent) -> Void) -> UUID {
    let id = UUID()
    observers.append((id, observer))
    return id
  }

  public func removeObserver(_ id: UUID) { observers.removeAll { $0.id == id } }

  @discardableResult
  public func register(tabID: String, engine: PageEngine, host: PageHost, nativeTag: Int? = nil, sessionGeneration: String? = nil, perform: @escaping Perform) -> PageRegistration {
    let token = PageRegistration(tabID: tabID, registrationGeneration: nextPageRegistrationGeneration())
    hasRegistered = true
    let descriptor = PageDescriptor(registration: token, engine: engine, host: host, nativeTag: nativeTag, sessionGeneration: sessionGeneration)
    let old = entries.updateValue(Entry(descriptor: descriptor, perform: perform), forKey: tabID)
    let abandoned = old.map { extract($0.descriptor.registration) } ?? []
    if let old { enqueue(.retired(old.descriptor.registration)) }
    enqueue(.registered(descriptor))
    for item in abandoned { enqueue(.failure(.retired(item.registration)), completion: item.completion) }
    scheduleDelivery()
    return token
  }

  public func retire(_ registration: PageRegistration) {
    guard rawDescriptor(registration) != nil else { return }
    entries.removeValue(forKey: registration.tabID)
    let abandoned = extract(registration)
    enqueue(.retired(registration))
    for item in abandoned { enqueue(.failure(.retired(registration)), completion: item.completion) }
    scheduleDelivery()
  }

  @discardableResult
  public func call(tabID: String, registrationGeneration: PageRegistrationGeneration? = nil, method: String, args: [PageValue], completion: @escaping Completion) -> UUID {
    let action: @MainActor () -> UUID = { self.callRaw(tabID: tabID, registrationGeneration: registrationGeneration, method: method, args: args, completion: completion) }
    return callScope?(action) ?? action()
  }

  @discardableResult
  public func call(tabID: String, registrationGeneration: PageRegistrationGeneration? = nil, command: PageCommand, completion: @escaping Completion) -> UUID {
    let action: @MainActor () -> UUID = { self.callRaw(tabID: tabID, registrationGeneration: registrationGeneration, command: command, completion: completion) }
    return callScope?(action) ?? action()
  }

  @discardableResult
  public func call(_ registration: PageRegistration, command: PageCommand, timeout: Duration? = nil, completion: @escaping Completion) -> UUID {
    let action: @MainActor () -> UUID = { self.callRaw(registration, command: command, timeout: timeout, completion: completion) }
    return callScope?(action) ?? action()
  }

  @discardableResult
  private func callRaw(tabID: String, registrationGeneration: PageRegistrationGeneration? = nil, method: String, args: [PageValue], completion: @escaping Completion) -> UUID {
    do {
      let command = try PageCommand.decode(method: method, args: args)
      return callRaw(tabID: tabID, registrationGeneration: registrationGeneration, command: command, completion: completion)
    } catch let error as PageRegistryError {
      return complete(.failure(error), completion: completion)
    } catch {
      return complete(.failure(.invalidValue), completion: completion)
    }
  }

  @discardableResult
  private func callRaw(tabID: String, registrationGeneration: PageRegistrationGeneration? = nil, command: PageCommand, completion: @escaping Completion) -> UUID {
    if let registrationGeneration {
      return callRaw(PageRegistration(tabID: tabID, registrationGeneration: registrationGeneration), command: command, completion: completion)
    }
    guard let entry = entries[tabID] else {
      return complete(.failure(.noPage(tabID)), completion: completion)
    }
    return callRaw(entry.descriptor.registration, command: command, completion: completion)
  }

  @discardableResult
  private func callRaw(_ registration: PageRegistration, command: PageCommand, timeout: Duration? = nil,
    completion: @escaping Completion) -> UUID {
    guard let entry = entries[registration.tabID], entry.descriptor.registration == registration else {
      return complete(.failure(.retired(registration)), completion: completion)
    }
    guard command.supports(engine: entry.descriptor.engine) else {
      return complete(.failure(.unsupported(entry.descriptor.engine, command.method)), completion: completion)
    }
    if command == .nativeTag, entry.descriptor.sessionGeneration == nil {
      return complete(.success(entry.descriptor.nativeTag.map { .number(Double($0)) } ?? .null), completion: completion)
    }
    if entry.descriptor.sessionGeneration == nil, entry.descriptor.engine == .webKit, case .takeControlPress = command {
      return complete(.success(.bool(true)), completion: completion)
    }
    let id = UUID()
    pending[id] = Pending(registration: registration, resultKind: command.resultKind, carriesPageData: command.carriesPageData, completion: completion)
    pendingOrder.append(id)
    let cancelDeadline: @MainActor () -> Void
    if command.waitsForTheUser {
      cancelDeadline = {}
    } else {
      cancelDeadline = scheduleTimeout(timeout ?? self.timeout) { [weak self] in
        self?.finish(id, result: .failure(.timedOut(registration)))
      }
    }
    guard pending[id] != nil else {
      cancelDeadline()
      return id
    }
    pending[id]?.cancelDeadline = cancelDeadline
    entry.perform(command) { [weak self] result in self?.finish(id, result: result) }
    return id
  }

  public func call<Output>(_ registration: PageRegistration, request: PageRequest<Output>) async throws -> Output {
    let awaiting = AwaitingCall()
    let value: PageValue = try await withTaskCancellationHandler {
      if Task.isCancelled { throw PageRegistryError.cancelled(registration) }
      return try await withCheckedThrowingContinuation { continuation in
        awaiting.id = call(registration, command: request.command) { continuation.resume(with: $0) }
      }
    } onCancel: {
      Task { @MainActor [weak self] in
        if let id = awaiting.id { self?.cancel(id) }
      }
    }
    return try request.decode(value)
  }

  public func cancel(_ id: UUID) {
    guard let item = pending[id] else { return }
    finish(id, result: .failure(.cancelled(item.registration)))
  }

  private func extract(_ registration: PageRegistration) -> [Pending] {
    let ids = pendingOrder.filter { pending[$0]?.registration == registration }
    let abandoned = ids.compactMap { id in
      let item = pending.removeValue(forKey: id)
      item?.cancelDeadline?()
      return item
    }
    pendingOrder.removeAll { pending[$0] == nil }
    return abandoned
  }

  private func finish(_ id: UUID, result: Result<PageValue, PageRegistryError>) {
    guard let item = pending.removeValue(forKey: id) else { return }
    pendingOrder.removeAll { $0 == id }
    item.cancelDeadline?()
    let output: Result<PageValue, PageRegistryError>
    if rawDescriptor(item.registration) == nil {
      output = .failure(.retired(item.registration))
    } else if case .success(let value) = result, !item.resultKind.accepts(value) {
      output = .failure(.invalidValue)
    } else {
      output = result
    }
    if item.carriesPageData { enqueue(output, registration: item.registration, completion: item.completion) }
    else { enqueue(output, completion: item.completion) }
    scheduleDelivery()
  }

  private func complete(_ result: Result<PageValue, PageRegistryError>, completion: @escaping Completion) -> UUID {
    let id = UUID()
    enqueue(result, completion: completion)
    scheduleDelivery()
    return id
  }

  private func enqueue(_ result: Result<PageValue, PageRegistryError>, completion: @escaping Completion) {
    deliveries.append { completion(result) }
  }

  private func enqueue(_ result: Result<PageValue, PageRegistryError>, registration: PageRegistration, completion: @escaping Completion) {
    deliveries.append { [weak self] in
      if case .success = result, self.map({ $0.rawDescriptor(registration) == nil }) ?? true {
        completion(.failure(.retired(registration)))
      } else {
        completion(result)
      }
    }
  }

  private func enqueue(_ event: PageRegistryEvent) {
    let receivers = observers.map(\.receive)
    deliveries.append { for receive in receivers { receive(event) } }
  }

  private func scheduleDelivery() {
    guard !schedulingDelivery else { return }
    schedulingDelivery = true
    defer { schedulingDelivery = false }
    while !deliveryPending, !deliveries.isEmpty {
      let id = UUID()
      deliveryID = id
      deliveryPending = true
      deliver { [weak self] in
        guard let self, self.deliveryID == id else { return }
        self.deliveryID = nil
        let action = self.deliveries.removeFirst()
        action()
        self.deliveryPending = false
        self.scheduleDelivery()
      }
    }
  }
}
