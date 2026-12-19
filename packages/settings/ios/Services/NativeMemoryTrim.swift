import AppKit
import SolaraCore
import CoreGraphics
#if !SOLARA_NATIVE_ONLY
import ExpoModulesCore
#endif
import Foundation
import os
import SolaraStore
import SolaraUI

#if !SOLARA_NATIVE_ONLY
private final class WeakHeapRuntime: @unchecked Sendable {
  private weak var context: AppContext?
  private weak var runtime: ExpoRuntime?

  init(context: AppContext, runtime: ExpoRuntime) {
    self.context = context
    self.runtime = runtime
  }

  func current() -> ExpoRuntime? {
    guard let runtime, context?._runtime === runtime else { return nil }
    return runtime
  }
}
#endif

@MainActor
final class NativeMemoryTrim {
  static let shared = NativeMemoryTrim()

  #if !SOLARA_NATIVE_ONLY
  weak var appContext: AppContext?
  #endif
  private var started = false
  private let quitState = OSAllocatedUnfairLock(initialState: (quitting: false, generation: 0))
  private var quitting: Bool { quitState.withLock { $0.quitting } }
  private var quitGeneration: Int { quitState.withLock { $0.generation } }
  private var baselineRevision = 0
  private var schedule: MemoryTrimSchedule?
  private var timer: DispatchWorkItem?
  private var generation = 0
  private var quitObservers: [NSObjectProtocol] = []

  private init() {}

  func startWhenReady(tries: Int = 40) {
    guard !started, MemoryTrimSchedule.enabled(environment: ProcessInfo.processInfo.environment) else { return }
    guard let store = NativeStoreHandle.store else {
      guard tries > 0 else { return NSLog("[memory] the native store never opened, so memory trim stays off") }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self.startWhenReady(tries: tries - 1) }
      return
    }
    started = true
    store.subscribe { [weak self] commit in
      let count = commit.state.tabs.count
      let revision = commit.rev
      DispatchQueue.main.async {
        guard let self, revision > self.baselineRevision else { return }
        if self.schedule?.tabsChanged(count: count, now: Self.now) == true { self.arm() }
      }
    }
    let baseline = store.snapshot
    baselineRevision = baseline.rev
    schedule = MemoryTrimSchedule(tabCount: baseline.state.tabs.count)
    for (name, quitting) in [("SolaraWillQuit", true), ("SolaraCoreQuitCancelled", false)] {
      quitObservers.append(NotificationCenter.default.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { _ in
        MainActor.assumeIsolated {
          let trim = NativeMemoryTrim.shared
          trim.quitState.withLock {
            $0.quitting = quitting
            if quitting { $0.generation += 1 }
          }
        }
      })
    }
  }

  private static var now: Double { (Date().timeIntervalSince1970 * 1000).rounded(.down) }

  private nonisolated static var inputIdleSeconds: Double {
    guard NSRunningApplication.current.isActive else { return 3600 }
    return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: UInt32.max)!)
  }

  func trim(completion: @escaping @Sendable (Bool) -> Void = { _ in }) {
    let requestedGeneration = quitGeneration
    var engineTrimmed = false
    let engineTrim = DispatchWorkItem { [weak self] in
      guard !engineTrimmed else { return }
      engineTrimmed = true
      guard let self, !self.quitting, self.quitGeneration == requestedGeneration else { return completion(false) }
      guard !["off", "0", "false"].contains(ProcessInfo.processInfo.environment["SOLARA_MEMORY_TRIM_ENGINE"] ?? "") else { return completion(false) }
      SolaraCoreServices.call("ac_memory_trim", profile: "", args: nil) { @Sendable result in completion(result["ok"] as? Bool == true) }
    }
    #if !SOLARA_NATIVE_ONLY
    guard !["off", "0", "false"].contains(ProcessInfo.processInfo.environment["SOLARA_MEMORY_TRIM_HEAP"] ?? ""),
          let runtime = appContext?._runtime else {
      engineTrim.perform()
      return
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: engineTrim)
    compactHeap(runtime, previous: nil, steps: 0, postponed: 0, due: nil, generation: requestedGeneration) {
      engineTrim.perform()
      engineTrim.cancel()
    }
    #else
    engineTrim.perform()
    #endif
  }

  #if !SOLARA_NATIVE_ONLY
  private func compactHeap(
    _ runtime: ExpoRuntime, previous: Double?, steps: Int, postponed: Int, due: DispatchTime?,
    generation: Int, finished: @escaping @MainActor () -> Void
  ) {
    guard !quitting, quitGeneration == generation, let context = appContext, context._runtime === runtime else { return finished() }
    let quitState = quitState
    let heapRuntime = WeakHeapRuntime(context: context, runtime: runtime)
    runtime.schedule { @Sendable in
      guard let runtime = heapRuntime.current(),
            quitState.withLock({ !$0.quitting && $0.generation == generation }) else {
        DispatchQueue.main.async { finished() }
        return
      }
      let started = DispatchTime.now()
      let late = due.map { started.uptimeNanoseconds >= $0.uptimeNanoseconds + 50_000_000 } ?? false
      let canCollect = !late && Self.inputIdleSeconds >= 2
      let result = Self.heapStep(runtime, previous: previous, collect: canCollect)
      DispatchQueue.main.async {
        guard let runtime = heapRuntime.current(), !self.quitting, self.quitGeneration == generation, self.appContext?._runtime === runtime,
              let result else { return finished() }
        if !canCollect {
          guard postponed < 30 else { return finished() }
          let next = DispatchTime.now() + 1
          DispatchQueue.main.asyncAfter(deadline: next) {
            guard let runtime = heapRuntime.current() else { return finished() }
            self.compactHeap(runtime, previous: result.before, steps: steps, postponed: postponed + 1, due: next, generation: generation, finished: finished)
          }
        } else if result.after < result.before, steps + 1 < 8 {
          let next = DispatchTime.now() + 0.25
          DispatchQueue.main.asyncAfter(deadline: next) {
            guard let runtime = heapRuntime.current() else { return finished() }
            self.compactHeap(runtime, previous: result.after, steps: steps + 1, postponed: postponed, due: next, generation: generation, finished: finished)
          }
        } else {
          finished()
        }
      }
    }
  }

  private nonisolated static func heapStep(
    _ runtime: ExpoRuntime, previous: Double?, collect: Bool
  ) -> (before: Double, after: Double)? {
    if let previous, !collect { return (previous, previous) }
    func heapSize() throws -> Double? {
      let value = try runtime.eval("""
        typeof globalThis.gc === "function" &&
          typeof globalThis.HermesInternal?.getInstrumentedStats === "function"
          ? globalThis.HermesInternal.getInstrumentedStats()?.js_heapSize
          : undefined
        """)
      return value.isNumber() ? value.getDouble() : nil
    }
    do {
      guard let before = try previous ?? heapSize() else { return nil }
      guard collect else { return (before, before) }
      let collected = try runtime.eval("""
        typeof globalThis.gc === "function" && (globalThis.gc(), true)
        """)
      guard collected.getBool() else { return nil }
      return (before, try heapSize() ?? before)
    } catch {
      return nil
    }
  }
  #endif

  private func arm() {
    timer?.cancel()
    timer = nil
    generation += 1
    guard let due = schedule?.dueAt else { return }
    let scheduledGeneration = generation
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.generation == scheduledGeneration else { return }
      self.timer = nil
      if self.schedule?.fire(now: Self.now, inputIdleSeconds: Self.inputIdleSeconds, quitting: self.quitting) == true {
        self.trim()
      }
      self.arm()
    }
    timer = work
    DispatchQueue.main.asyncAfter(deadline: .now() + max(0, due - Self.now) / 1000, execute: work)
  }
}
