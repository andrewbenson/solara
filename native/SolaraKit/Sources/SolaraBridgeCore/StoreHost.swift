import Foundation
import SolaraPersistence
import SolaraStore

public struct StoreHost: Sendable {
  public let bridge: StoreBridge
  public let writer: PersistenceWriter?
  private let quitStages: QuitFlush.Stages?

  public init(
    store: Store, ownsWorkspace: Bool, folder: URL,
    themeSchedule: @escaping LaunchPageTheme.Schedule = { delay, work in
      DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: work)
    },
    restoreTrouble: (String) -> Void = { _ in },
    makeWriter: (Store) -> PersistenceWriter?,
    makeBridge: (Store) -> StoreBridge = { StoreBridge(store: $0) },
    quitStages: QuitFlush.Stages? = nil
  ) {
    if ownsWorkspace {
      do { try LaunchPageTheme.restore(store: store, folder: folder) }
      catch { restoreTrouble("\(error)") }
      store.startLaunchPageThemeTimers(after: themeSchedule)
    }
    writer = makeWriter(store)
    bridge = makeBridge(store)
    self.quitStages = quitStages
  }

  public func deliverPageCallback(_ action: @escaping @MainActor () -> Void) {
    bridge.store.afterSequence {
      DispatchQueue.main.async { action() }
    }
  }

  public func prepareTermination(barrierTimeout: TimeInterval, writerTimeout: TimeInterval) -> (QuitFlush.AttemptResult, Int) {
    let revision = bridge.store.committedSnapshot.rev
    return (QuitFlush.attempt(store: bridge.store, writer: writer, barrierTimeout: barrierTimeout,
      writerTimeout: writerTimeout, stages: quitStages), revision)
  }

  public func termination(reusingCheckpointFrom revision: Int? = nil) -> FlushResult {
    flushForQuit(reusingCheckpointFrom: revision)
  }

  public func flush(timeout: TimeInterval) -> FlushResult { flushForQuit(writerTimeout: timeout) }

  public func flushForQuit(barrierTimeout: TimeInterval = 0.5, writerTimeout: TimeInterval = 0.5, reusingCheckpointFrom revision: Int? = nil) -> FlushResult {
    QuitFlush.run(store: bridge.store, writer: writer, barrierTimeout: barrierTimeout, writerTimeout: writerTimeout, stages: quitStages, reusingCheckpointFrom: revision)
  }
}
