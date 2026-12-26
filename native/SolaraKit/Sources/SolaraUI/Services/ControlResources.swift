import Darwin
import Foundation
import SolaraModel

struct ResourceClock {
  let awake: Double
  let continuous: Double

  static func now() -> Self {
    Self(awake: Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9,
      continuous: Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9)
  }

  func seconds(since first: Self) -> Double? {
    let interval = awake - first.awake
    guard interval > 0, abs(continuous - first.continuous - interval) < 0.01 else { return nil }
    return interval
  }
}

extension TabCPUSample {
  func percent(since first: Self?) -> Double? {
    guard let first, measurementId == first.measurementId, cpuMs >= first.cpuMs, elapsedMs > first.elapsedMs else { return nil }
    let value = (cpuMs - first.cpuMs) * 100 / (elapsedMs - first.elapsedMs)
    return value.isFinite ? value : nil
  }
}

struct ProcessEnergy {
  let start: UInt64
  let nanojoules: UInt64

  static func read(_ pid: pid_t) -> Self? {
    var info = rusage_info_v6()
    let result = withUnsafeMutablePointer(to: &info) { pointer in
      pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) }
    }
    guard result == 0, info.ri_proc_start_abstime > 0 else { return nil }
    return Self(start: info.ri_proc_start_abstime, nanojoules: info.ri_energy_nj)
  }

  func power(since first: Self?, seconds: Double) -> Double? {
    guard let first, first.start == start, first.nanojoules > 0, nanojoules >= first.nanojoules, seconds > 0 else { return nil }
    return Double(nanojoules - first.nanojoules) / 1e6 / seconds
  }
}

struct PowerSample {
  let clock: ResourceClock
  var renderers: [String: pid_t]
  var energy: [pid_t: ProcessEnergy]
  let helpers: Set<pid_t>
  var otherRenderers: Set<pid_t> = []
  var hasHiddenPages = false

  static func isRenderer(_ path: String) -> Bool {
    guard let name = path.split(separator: "/").last else { return false }
    return name.contains(" Helper") && name.hasSuffix("Renderer)")
  }

  static func isHelper(_ path: String) -> Bool {
    guard let name = path.split(separator: "/").last else { return false }
    return name.contains(" Helper") && !name.hasSuffix("Renderer)")
  }

  static func read(_ renderers: [String: pid_t], visible: Set<String>, hasHiddenPages: Bool) -> Self {
    let app = getpid()
    var children = [pid_t](repeating: 0, count: 128)
    while true {
      let count = children.withUnsafeMutableBytes { proc_listchildpids(app, $0.baseAddress, Int32($0.count)) }
      if count < children.count {
        children.removeLast(children.count - max(0, Int(count)))
        break
      }
      children += [pid_t](repeating: 0, count: children.count)
    }
    let clock = ResourceClock.now()
    var energy = [pid_t: ProcessEnergy]()
    energy[app] = ProcessEnergy.read(app)
    var helpers = Set<pid_t>()
    var otherRenderers = Set<pid_t>()
    let mapped = Set(renderers.values)
    let excluded = Set(renderers.compactMap { visible.contains($0.key) ? nil : $0.value })
    var path = [CChar](repeating: 0, count: 4096)
    for pid in children where pid > 0 && !excluded.contains(pid) {
      if !mapped.contains(pid) {
        let size = proc_pidpath(pid, &path, UInt32(path.count))
        guard size > 0 else { continue }
        let name = String(decoding: path.prefix(Int(size)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        if isHelper(name) {
          helpers.insert(pid)
        } else if !hasHiddenPages && isRenderer(name) {
          otherRenderers.insert(pid)
        } else {
          continue
        }
      }
      energy[pid] = ProcessEnergy.read(pid)
    }
    return Self(clock: clock, renderers: renderers, energy: energy, helpers: helpers,
      otherRenderers: otherRenderers, hasHiddenPages: hasHiddenPages)
  }

  func report(since first: Self, tabs: [JSONValue], blocked: Int) -> JSONValue {
    let seconds = clock.seconds(since: first.clock)
    func power(_ pid: pid_t) -> Double? {
      guard let seconds else { return nil }
      return energy[pid]?.power(since: first.energy[pid], seconds: seconds)
    }
    func sum(_ values: [Double?]) -> Double? {
      let measured = values.compactMap { $0 }
      guard seconds != nil, values.isEmpty || !measured.isEmpty else { return nil }
      return measured.reduce(0, +)
    }
    var unmeasured = Set<pid_t>()
    func subtotal(_ before: Set<pid_t>, _ after: Set<pid_t>) -> Double? {
      sum(before.union(after).sorted().map { pid in
        let value = before.contains(pid) && after.contains(pid) ? power(pid) : nil
        if value == nil { unmeasured.insert(pid) }
        return value
      })
    }
    let visible = Set(tabs.compactMap { $0["id"]?.string })
    let old = Dictionary(grouping: first.renderers, by: \.value).mapValues { Set($0.map(\.key)) }
    let current = Dictionary(grouping: renderers, by: \.value).mapValues { Set($0.map(\.key)) }
    let tabPIDs = Set(visible.compactMap { first.renderers[$0] } + visible.compactMap { renderers[$0] })
    unmeasured.formUnion(tabPIDs)
    var groups = [JSONValue]()
    var seen = Set<pid_t>()
    let byID = Dictionary(tabs.compactMap { tab in tab["id"]?.string.map { ($0, tab) } }, uniquingKeysWith: { first, _ in first })
    for tab in tabs {
      guard let id = tab["id"]?.string, let pid = renderers[id], let members = current[pid] else {
        groups.append(["tabs": .array([tab]), "mW": .null])
        continue
      }
      guard seen.insert(pid).inserted else { continue }
      let allowed = members.intersection(visible)
      let reading = allowed == members && old[pid] == members ? power(pid) : nil
      if reading != nil { unmeasured.remove(pid) }
      groups.append(["tabs": .array(allowed.sorted().compactMap { byID[$0] }), "mW": reading.map(JSONValue.number) ?? .null])
    }
    groups.sort { ($0["mW"]?.number ?? -1) > ($1["mW"]?.number ?? -1) }
    let app = power(getpid())
    let tabPower = sum(groups.map { $0["mW"]?.number })
    let helperPower = subtotal(first.helpers, helpers)
    let missingRenderer = !visible.isSubset(of: first.renderers.keys) || !visible.isSubset(of: renderers.keys)
    let includeOthers = blocked == 0 && !first.hasHiddenPages && !hasHiddenPages && !missingRenderer
      && visible.isSuperset(of: first.renderers.keys) && visible.isSuperset(of: renderers.keys)
    let otherPower = includeOthers
      ? subtotal(first.otherRenderers.subtracting(tabPIDs), otherRenderers.subtracting(tabPIDs)) : nil
    let total = app.map { $0 + (tabPower ?? 0) + (helperPower ?? 0) + (otherPower ?? 0) }
    let issue: JSONValue
    if seconds == nil { issue = "sleep" }
    else if first.energy[getpid()]?.nanojoules == 0 || energy[getpid()]?.nanojoules == 0 { issue = "zeroEnergyCounter" }
    else if app == nil { issue = "incompleteSample" }
    else if missingRenderer { issue = "missingRenderer" }
    else { issue = .null }
    var result: JSONObject = [
      "appMW": app.map(JSONValue.number) ?? .null, "tabsMW": tabPower.map(JSONValue.number) ?? .null,
      "helpersMW": helperPower.map(JSONValue.number) ?? .null,
      "otherRenderersIncluded": .bool(includeOthers), "unmeasuredProcesses": JSONValue(unmeasured.count),
      "totalMW": total.map(JSONValue.number) ?? .null, "unavailableReason": issue,
      "groups": .array(groups), "blockedProfiles": JSONValue(blocked),
      "screenIncluded": false, "seconds": seconds.map(JSONValue.number) ?? .null
    ]
    if includeOthers { result["otherRenderersMW"] = otherPower.map(JSONValue.number) ?? .null }
    return .object(result)
  }
}
