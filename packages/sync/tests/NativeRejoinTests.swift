import XCTest
@testable import SolaraLegacySyncCore

final class NativeRejoinTests: XCTestCase {
  @MainActor func testWaitsForRefreshAndReplicaBeforeClaimingOnce() async {
    var refresh = true
    var replica = true
    var claims = 0
    let drain = Task { @MainActor in
      refresh = false
      try await Task.sleep(for: .milliseconds(40))
      replica = false
    }
    let result = await NativeRejoin.acquire(busy: { refresh || replica }, valid: { true }) {
      XCTAssertFalse(refresh || replica)
      claims += 1
      return true
    }
    _ = try? await drain.value
    XCTAssertEqual(result, true)
    XCTAssertEqual(claims, 1)
  }

  @MainActor func testChangedInstallationWhileWaitingRefusesClaim() async {
    var busy = true
    var current = true
    let change = Task { @MainActor in
      current = false
      busy = false
    }
    let result = await NativeRejoin.acquire(busy: { busy }, valid: { current }) {
      XCTFail("Claimed a different installation")
      return true
    }
    await change.value
    XCTAssertNil(result)
  }

  @MainActor func testCancelledWaitDoesNotClaim() async {
    let waiter = Task { @MainActor in
      await NativeRejoin.acquire(busy: { false }, valid: { true }) {
        XCTFail("Claimed after cancellation")
        return true
      }
    }
    waiter.cancel()
    let result = await waiter.value
    XCTAssertNil(result)
  }

  @MainActor func testTimeoutDoesNotTakeOver() async {
    let result = await NativeRejoin.acquire(timeout: .milliseconds(30), busy: { true }, valid: { true }) {
      XCTFail("Claimed while busy")
      return true
    }
    XCTAssertNil(result)
  }
}
