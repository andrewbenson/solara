import Foundation
import SolaraSync
import Synchronization
import Testing

final class LoginBox: Sendable {
  let present = Mutex(true)
  let restores = Mutex(0)
}

@Suite struct ReviewSealedReplaceTests {
  @Test func saveRefusalRestores() async throws {
    let box = LoginBox()
    let ok = try await replaceSealedLogin(
      remove: { box.present.withLock { $0 = false }; return true },
      save: { false },
      restore: {
        try Task.checkCancellation()
        box.restores.withLock { $0 += 1 }
        box.present.withLock { $0 = true }
        return true
      })
    #expect(!ok)
    #expect(box.present.withLock { $0 })
    #expect(box.restores.withLock { $0 } == 1)
  }

  @Test func saveThrowingAfterDeleteKeepsTheLogin() async throws {
    let box = LoginBox()
    _ = try? await replaceSealedLogin(
      remove: { box.present.withLock { $0 = false }; return true },
      save: { throw CancellationError() },
      restore: {
        try Task.checkCancellation()
        box.restores.withLock { $0 += 1 }
        box.present.withLock { $0 = true }
        return true
      })
    #expect(box.present.withLock { $0 })
    #expect(box.restores.withLock { $0 } == 1)
  }

  @Test func cancellationAfterDeleteKeepsTheLogin() async throws {
    let box = LoginBox()
    let task = Task {
      try await replaceSealedLogin(
        remove: { box.present.withLock { $0 = false }; withUnsafeCurrentTask { $0?.cancel() }; return true },
        save: { true },
        restore: {
        try Task.checkCancellation()
        box.restores.withLock { $0 += 1 }
        box.present.withLock { $0 = true }
        return true
      })
    }
    _ = try? await task.value
    #expect(box.present.withLock { $0 })
    #expect(box.restores.withLock { $0 } == 1)
  }
}
