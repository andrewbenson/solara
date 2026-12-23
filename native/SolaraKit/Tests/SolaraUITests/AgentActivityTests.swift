import AppKit
import SolaraModel
import Testing
@testable import SolaraUI

@MainActor
@Suite struct AgentActivityTests {
  @Test func eitherDowngradeStopsWorkEvenWhenMinimumIsUnchanged() {
    let profile = Profile(id: "default", name: "A", color: "blue", icon: nil, createdAt: 1)
    var policy = AgentPolicy()
    policy.reconcile([profile], blocked: [])
    policy.enabled = true
    policy.clients["app"] = AgentClient(cap: .developer)
    var changed = policy
    changed.clients["app"]?.cap = .act
    #expect(!changed.allowsContinuation(from: policy, client: "app", profile: profile))
    policy.clients["app"]?.cap = .read
    policy.setLevel(.developer, for: profile)
    changed = policy
    changed.setLevel(.act, for: profile)
    #expect(!changed.allowsContinuation(from: policy, client: "app", profile: profile))
    #expect(policy.allowsContinuation(from: changed, client: "app", profile: profile))
    changed.clients["app"] = nil
    #expect(!changed.allowsContinuation(from: policy, client: "app", profile: profile))
  }

  @Test func overlappingCallsAndReusedRows() {
    let mark = AgentMark(frame: .zero)
    mark.tabId = "agent-test-a"
    #expect(mark.isHidden)
    let first = AgentActivity.begin(tabId: "agent-test-a")
    let second = AgentActivity.begin(tabId: "agent-test-a")
    #expect(!mark.isHidden)
    AgentActivity.end(first)
    AgentActivity.end(first)
    #expect(!mark.isHidden)
    mark.tabId = "agent-test-b"
    #expect(mark.isHidden)
    mark.tabId = "agent-test-a"
    #expect(!mark.isHidden)
    AgentActivity.end(second)
    #expect(mark.isHidden)
  }
}
