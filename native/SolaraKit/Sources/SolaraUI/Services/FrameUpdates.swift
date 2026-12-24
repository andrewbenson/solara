import AppKit

@MainActor
public enum FrameUpdates {
  public static let passLimit = 8
  private final class Update {
    weak var owner: AnyObject?
    let key: ObjectIdentifier
    var pass: UInt64
    var render: @MainActor () -> Void

    init(owner: AnyObject, pass: UInt64, render: @escaping @MainActor () -> Void) {
      self.owner = owner
      key = ObjectIdentifier(owner)
      self.pass = pass
      self.render = render
    }
  }
  private static var pass: UInt64 = 0
  private static var passes = 0
  private static var pending: [ObjectIdentifier: Update] = [:]
  private static var order: [Update] = []
  private static var observer: CFRunLoopObserver?
  private static var flushPosted = false
  #if SOLARA_PROBES
  public static var probePendingJobs: Int { pending.count }
  #endif

  public static func schedule(_ owner: AnyObject, _ render: @escaping @MainActor () -> Void) {
    let needsWake = order.isEmpty
    let key = ObjectIdentifier(owner)
    if let update = pending[key], update.owner === owner {
      update.render = render
      guard update.pass != pass else { return }
      update.pass = pass
      order.append(update)
    } else {
      let update = Update(owner: owner, pass: pass, render: render)
      pending[key] = update
      order.append(update)
    }
    installObserver()
    if needsWake { CFRunLoopWakeUp(CFRunLoopGetMain()) }
  }

  public static func flush() {
    let outermost = passes == 0
    defer { if outermost { passes = 0 } }
    while !order.isEmpty, passes < passLimit {
      passes += 1
      let updates = order
      pass &+= 1
      order = []
      for update in updates {
        guard pending[update.key] === update else { continue }
        pending[update.key] = nil
        #if SOLARA_PROBES
        NativeWorkCounters.deferredJobs += 1
        #endif
        update.render()
      }
    }
    if outermost, !order.isEmpty { postFlush() }
  }

  public nonisolated static func readOnMain<T: Sendable>(_ read: @MainActor () throws -> T) rethrows -> T {
    try MainActor.assumeIsolated {
      flush()
      return try read()
    }
  }

  private static func postFlush() {
    guard !flushPosted else { return }
    flushPosted = true
    #if DEBUG
      FileHandle.standardError.write(Data("FrameUpdates: renders still scheduling after \(passLimit) passes; continuing next turn\n".utf8))
    #endif
    let main = CFRunLoopGetMain()
    CFRunLoopPerformBlock(main, CFRunLoopMode.commonModes.rawValue) {
      MainActor.assumeIsolated {
        flushPosted = false
        flush()
      }
    }
    CFRunLoopWakeUp(main)
  }

  private static func installObserver() {
    guard observer == nil else { return }
    let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue
    let created = CFRunLoopObserverCreateWithHandler(nil, activities, true, 1_000_000) { _, _ in
      MainActor.assumeIsolated { flush() }
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), created, .commonModes)
    observer = created
  }
}
