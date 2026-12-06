import SolaraModel

public struct PageExecutionMemory: Sendable {
  public struct Execution: Equatable, Sendable {
    public let sequence: Int?
    public let revision: Int
  }

  private struct Request: Sendable {
    let execution: Execution
    let url: String
  }

  private var initial: Request?
  private var staged: Request?
  private var requested: Request?
  private var capturedConstructor: Request?

  public init(initial: TabNavigationRequest?, revision: Int = 0) {
    self.initial = initial.map { Request(execution: Execution(sequence: Self.safeSequence($0.seq), revision: revision), url: $0.url) }
  }

  public mutating func stage(navigation: TabNavigationRequest?, url: String, userInitiated: Bool, revision: Int = 0) {
    let seq = navigation.flatMap { request in
      request.url == url && request.userInitiated == userInitiated ? Self.safeSequence(request.seq) : nil
    }
    staged = Request(execution: Execution(sequence: seq, revision: revision), url: url)
  }

  public mutating func finishStaging() { staged = nil }

  public mutating func accepted(url: String) {
    initial = nil
    requested = staged.flatMap { $0.url == url ? $0 : nil }
    staged = nil
  }

  public mutating func constructorCaptured(url: String) {
    let candidate = requested ?? initial
    capturedConstructor = candidate.flatMap { $0.url == url ? $0 : nil }
  }

  public mutating func executed(url: String, constructor: Bool) -> Int? {
    execution(url: url, constructor: constructor)?.sequence
  }

  public mutating func execution(url: String, constructor: Bool) -> Execution? {
    let candidate = constructor ? capturedConstructor : requested
    return candidate.flatMap { $0.url == url ? $0.execution : nil }
  }

  private static func safeSequence(_ sequence: Int) -> Int? {
    sequence >= 0 && sequence <= 9_007_199_254_740_991 ? sequence : nil
  }
}
