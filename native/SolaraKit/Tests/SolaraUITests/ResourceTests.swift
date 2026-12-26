import Darwin
import SolaraModel
import Testing
@testable import SolaraUI

struct ResourceTests {
  @Test func helpersExcludeAllRendererVariants() {
    #expect(PowerSample.isHelper("Solara Helper (GPU)"))
    #expect(PowerSample.isHelper("Solara Helper (Aperitif)"))
    #expect(!PowerSample.isHelper("Solara Helper (Renderer)"))
    #expect(!PowerSample.isHelper("/Helpers/Solara Helper (Aperitif Renderer)"))
    #expect(!PowerSample.isHelper("/Solara Helper.app/Contents/MacOS/other"))
  }

  @Test func counters() {
    let first = ProcessEnergy(start: 9, nanojoules: 500)
    #expect(first.power(since: nil, seconds: 1) == nil)
    #expect(first.power(since: first, seconds: 1) == 0)
    #expect(first.power(since: .init(start: 9, nanojoules: 0), seconds: 1) == nil)
    #expect(first.power(since: .init(start: 9, nanojoules: 501), seconds: 1) == nil)
    #expect(first.power(since: .init(start: 8, nanojoules: 1), seconds: 1) == nil)
    #expect(ProcessEnergy(start: 9, nanojoules: 250000500).power(since: first, seconds: 2) == 125)
    #expect(ResourceClock(awake: 3, continuous: 8).seconds(since: .init(awake: 1, continuous: 2)) == nil)
    let cpu = TabCPUSample(cpuMs: 2300, elapsedMs: 1100, measurementId: "a")
    #expect(cpu.percent(since: .init(cpuMs: 300, elapsedMs: 100, measurementId: "a")) == 200)
    #expect(cpu.percent(since: .init(cpuMs: 300, elapsedMs: 100, measurementId: "b")) == nil)
  }

  @Test func totalsRequireStableProcessesAndCounters() {
    let tabs: [JSONValue] = [["id": "a"]]
    let mapping: [String: pid_t] = ["a": 42]
    let first = PowerSample(clock: .init(awake: 10, continuous: 10), renderers: mapping,
      energy: [getpid(): .init(start: 1, nanojoules: 10), 42: .init(start: 2, nanojoules: 20),
        43: .init(start: 3, nanojoules: 30)], helpers: [43])
    var last = PowerSample(clock: .init(awake: 12, continuous: 12), renderers: mapping,
      energy: [getpid(): .init(start: 1, nanojoules: 4000010), 42: .init(start: 2, nanojoules: 6000020),
        43: .init(start: 3, nanojoules: 10000030)], helpers: [43])
    let report = last.report(since: first, tabs: tabs, blocked: 0)
    #expect(report["totalMW"] == 10)
    #expect(report["appMW"] == 2)
    #expect(report["tabsMW"] == 3)
    #expect(report["helpersMW"] == 5)
    #expect(report["screenIncluded"] == false)
    let changed = PowerSample(clock: last.clock, renderers: mapping, energy: last.energy, helpers: [43, 44])
    #expect(changed.report(since: first, tabs: tabs, blocked: 0)["totalMW"] == 10)
    last.energy[42] = nil
    #expect(last.report(since: first, tabs: tabs, blocked: 0)["tabsMW"] == .null)
    last.energy[getpid()] = .init(start: 1, nanojoules: 0)
    let missing = last.report(since: first, tabs: tabs, blocked: 0)
    #expect(missing["unavailableReason"] == "zeroEnergyCounter")
    #expect(missing["appMW"] == .null)
    #expect(missing["totalMW"] == .null)
  }

  @Test func sharedAndHidden() {
    let tabs: [JSONValue] = [["id": "a", "title": "A"], ["id": "b", "title": "B"], ["id": "c", "title": "C"]]
    let mapping: [String: Int32] = ["a": 4, "b": 4, "c": 5, "secret": 6]
    let first = PowerSample(clock: .init(awake: 1, continuous: 1), renderers: mapping,
      energy: [4: .init(start: 3, nanojoules: 5), 5: .init(start: 6, nanojoules: 1)], helpers: [])
    var last = PowerSample(clock: .init(awake: 2, continuous: 2), renderers: mapping,
      energy: [4: .init(start: 3, nanojoules: 5000005), 5: .init(start: 6, nanojoules: 1000001)], helpers: [])
    let report = last.report(since: first, tabs: tabs, blocked: 1)
    #expect(report["tabsMW"] == 6)
    #expect(report["groups"]?.array?.count == 2)
    #expect(report["groups"]?.array?.first?["tabs"] == .array(Array(tabs.prefix(2))))
    #expect(!report.text().contains("secret"))
    last.renderers["secret"] = 4
    #expect(last.report(since: first, tabs: tabs, blocked: 1)["tabsMW"] == 1)
    last.energy.removeValue(forKey: 5)
    #expect(last.report(since: first, tabs: tabs, blocked: 1)["totalMW"] == .null)
  }

  private func sample(_ time: Int, app: UInt64, helpers: Set<pid_t> = [43], renderer: pid_t = 42,
    other: Set<pid_t> = [], hidden: Bool = false) -> PowerSample {
    var energy = [pid_t: ProcessEnergy]()
    for pid in helpers.union(other).union([renderer, getpid()]) {
      energy[pid] = .init(start: UInt64(pid), nanojoules: 100 + (pid == getpid() ? app : 0) * 1_000_000)
    }
    return PowerSample(clock: .init(awake: Double(time), continuous: Double(time)), renderers: ["a": renderer],
      energy: energy, helpers: helpers, otherRenderers: other, hasHiddenPages: hidden)
  }

  @Test func idleProcesses() {
    let first = sample(1, app: 0)
    for draw: UInt64 in [0, 1250] {
      let result = sample(2, app: draw).report(since: first, tabs: [["id": "a"]], blocked: 0)
      #expect(result["totalMW"]?.number == Double(draw))
      #expect(result["helpersMW"] == 0)
      #expect(result["tabsMW"] == 0)
      #expect(result["groups"]?.array?.first?["mW"] == 0)
      #expect(result["unmeasuredProcesses"] == 0)
      #expect(result["unavailableReason"] == .null)
    }
  }

  @Test func processTurnover() {
    let first = sample(1, app: 0, helpers: [43, 44])
    var last = sample(2, app: 1250, helpers: [43, 45], renderer: 46)
    last.energy[43] = .init(start: 43, nanojoules: 5_000_100)
    let result = last.report(since: first, tabs: [["id": "a"]], blocked: 0)
    #expect(result["totalMW"] == 1255)
    #expect(result["helpersMW"] == 5)
    #expect(result["unmeasuredProcesses"] == 4)
    #expect(result["groups"]?.array?.first?["mW"] == .null)
    last.energy[getpid()] = nil
    #expect(last.report(since: first, tabs: [["id": "a"]], blocked: 0)["totalMW"] == .null)
  }

  @Test func anonymousRenderersRequireFullAccessAtBothReads() {
    #expect(PowerSample.isRenderer("Solara Helper (Aperitif Renderer)"))
    #expect(PowerSample.isRenderer("/Helpers/Solara Helper (Renderer)"))
    #expect(!PowerSample.isRenderer("Solara Helper (GPU)"))
    for (before, after, blocked) in [(false, false, 0), (true, false, 0), (false, true, 0), (false, false, 1)] {
      let first = sample(1, app: 0, other: [44], hidden: before)
      var last = sample(2, app: 1250, other: [44, 45], hidden: after)
      last.energy[44] = .init(start: 44, nanojoules: 750_000_100)
      let result = last.report(since: first, tabs: [["id": "a"]], blocked: blocked)
      if before || after || blocked > 0 {
        #expect(result["otherRenderersMW"] == nil)
        #expect(result["otherRenderersIncluded"] == false)
        #expect(result["totalMW"] == 1250)
        #expect(result["unmeasuredProcesses"] == 0)
      } else {
        #expect(result["otherRenderersMW"] == 750)
        #expect(result["otherRenderersIncluded"] == true)
        #expect(result["totalMW"] == 2000)
        #expect(result["unmeasuredProcesses"] == 1)
      }
    }
  }

  @Test func incompleteMappingDoesNotRelabelTabsAsExtensions() {
    var first = sample(1, app: 0, other: [44])
    var last = sample(2, app: 10, other: [44])
    first.renderers = [:]
    last.renderers = [:]
    last.energy[44] = .init(start: 44, nanojoules: 5_000_000_100)
    let report = last.report(since: first, tabs: [["id": "a"]], blocked: 0)
    #expect(report["otherRenderersIncluded"] == false)
    #expect(report["otherRenderersMW"] == nil)
    #expect(report["totalMW"] == 10)
    #expect(report["unavailableReason"] == "missingRenderer")
  }

  @Test func hiddenRendererCannotChangeAnyNumber() {
    var first = sample(1, app: 0, other: [44])
    var last = sample(2, app: 10, other: [44])
    first.renderers["secret"] = 42
    last.renderers["secret"] = 42
    let tabs: [JSONValue] = [["id": "a"]]
    let baseline = last.report(since: first, tabs: tabs, blocked: 1)
    #expect(baseline["totalMW"] == 10)
    #expect(baseline["tabsMW"] == .null)
    #expect(baseline["unmeasuredProcesses"] == 1)
    last.energy[42] = .init(start: 42, nanojoules: 5_000_000_100)
    last.energy[44] = .init(start: 44, nanojoules: 9_000_000_100)
    last.renderers["another"] = 45
    #expect(last.report(since: first, tabs: tabs, blocked: 1) == baseline)
  }
}
