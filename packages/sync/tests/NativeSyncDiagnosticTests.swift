import XCTest
@testable import SolaraLegacySyncCore

final class NativeSyncDiagnosticTests: XCTestCase {
  func testEveryDiagnosticContainsOnlyItsCategoryAndCount() {
    let categories = [
      "cycle admission refused", "cycle timed out", "cycle host refused", "cycle chain refused",
      "cycle failed at chain admission", "cycle failed at local recovery",
      "cycle failed at password ledger", "cycle failed at replica",
      "cycle failed at store anchor", "cycle failed at checkpoint", "wire records refused",
      "handover to Swift completed", "handover to Swift refused",
      "handover checkpoint recovered", "handover checkpoint recovery refused",
      "Swift retirement refused",
      "damaged local state: this launch runs JS sync to repair it",
      "damaged local state: JS repair refused, the engine was already chosen",
      "damaged local state: Swift repairs it this launch",
      "damaged local state: Swift repaired it",
      "damaged local state: Swift repaired it but left superseded deltas",
    ]
    XCTAssertEqual(
      Set(NativeSyncDiagnostic.allCases.map { $0.message(count: 7) }),
      Set(categories.map { "Native sync: \($0) (count=7)" })
    )
  }
}
