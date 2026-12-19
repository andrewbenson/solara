public enum NativeSyncDamagedStateRepair: String, Sendable {
  case none
  case pending
  case repaired
  case refused
}

public enum NativeSyncSelection {
  public static let enabled = true
}
