import AppKit
import SolaraCore
import CoreGraphics
import Foundation
import os
import SolaraStore
import SolaraUI

@MainActor
final class NativeMemoryTrim {
  static let shared = NativeMemoryTrim()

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
    engineTrim.perform()
  }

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
