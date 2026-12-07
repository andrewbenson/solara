import Foundation
import os

enum NativeSyncDiagnostic: String, CaseIterable {
  case cycleAdmissionRefused = "cycle admission refused"
  case cycleTimedOut = "cycle timed out"
  case cycleHostRefused = "cycle host refused"
  case chainRefused = "cycle chain refused"
  case chainFailed = "cycle failed at chain admission"
  case recoveryFailed = "cycle failed at local recovery"
  case ledgerFailed = "cycle failed at password ledger"
  case replicaFailed = "cycle failed at replica"
  case anchorFailed = "cycle failed at store anchor"
  case checkpointFailed = "cycle failed at checkpoint"
  case wireRefused = "wire records refused"
  case swiftClaimed = "handover to Swift completed"
  case swiftClaimRefused = "handover to Swift refused"
  case checkpointRecovered = "handover checkpoint recovered"
  case checkpointRecoveryRefused = "handover checkpoint recovery refused"
  case retirementRefused = "Swift retirement refused"
  case repairWithJavaScript = "damaged local state: this launch runs JS sync to repair it"
  case repairTooLate = "damaged local state: JS repair refused, the engine was already chosen"
  case repairInSwift = "damaged local state: Swift repairs it this launch"
  case repairedInSwift = "damaged local state: Swift repaired it"
  case repairUnfinished = "damaged local state: Swift repaired it but left superseded deltas"

  private static let log = OSLog(subsystem: Bundle.main.bundleIdentifier ?? "Solara", category: "native-sync")

  func message(count: Int = 1) -> String {
    "Native sync: \(rawValue) (count=\(count))"
  }

  func log(count: Int = 1, type: OSLogType = .default) {
    os_log("%{public}@", log: Self.log, type: type, message(count: count))
  }
}
