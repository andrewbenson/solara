@MainActor
enum NativeRejoin {
  static func acquire<T>(timeout: Duration = .seconds(8), busy: () -> Bool, valid: () -> Bool, begin: () -> T?) async -> T? {
    let deadline = ContinuousClock.now + timeout
    while !Task.isCancelled, ContinuousClock.now < deadline, valid() {
      if !busy() { return begin() }
      do { try await Task.sleep(for: .milliseconds(25)) }
      catch { return nil }
    }
    return nil
  }
}
