import Darwin
import Foundation
import SolaraModel

enum PageDiagnostics {
  static func expression(_ request: ControlWire.Request) -> String {
    let seconds = request.arguments["seconds"]?.int ?? 3
    let duration = request.arguments["reload"] == true ? 0 : seconds * 1000
    let artifact = request.arguments["artifact"] == true
    let body = timeline + (request.command == "audit_page" ? audit : performance)
    return "(()=>{const duration=\(duration),save=\(artifact);\n" + body + "\n})()"
  }

  static let timeline = #"""
    const p = performance
    const nav = p.getEntriesByType("navigation")[0]
    const read = type => {
      if (!PerformanceObserver.supportedEntryTypes.includes(type)) return []
      const observer = new PerformanceObserver(()=>{})
      try {
        observer.observe({type, buffered:true})
        return observer.takeRecords()
      } finally {
        observer.disconnect()
      }
    }
    const resources = p.getEntriesByType("resource")
    const lcp = read("largest-contentful-paint").at(-1)
    const ms = n => Number.isFinite(n) ? Math.round(n)+" ms" : "unavailable"
    const load = nav?.loadEventEnd || undefined
    const ttfb = nav?.responseStart
    const timing = "TTFB "+ms(ttfb)+", load "+ms(load)+", LCP "+ms(lcp?.startTime)
    """# + "\n"

  static let audit = #"""
    const checks = []
    const check = (pass,label) => checks.push((pass ? "PASS " : "FAIL ")+label)
    const all = selector => Array.from(document.querySelectorAll(selector))
    const meta = name => document.querySelector('meta[name="'+name+'" i]')?.content.trim()
    checks.push("Accessibility")
    check(document.documentElement.lang.trim(),"document language")
    check(document.title.trim(),"page title")
    check(!document.querySelector("img:not([alt])"),"image alt attributes")
    const unnamed = all("input:not([type=hidden]),textarea,select,button,a[href]").filter(e =>
      !(e.getAttribute("aria-label")?.trim() || e.getAttribute("aria-labelledby")?.split(/\s+/).some(id=>document.getElementById(id)?.textContent.trim())
        || Array.from(e.labels||[]).some(l=>l.textContent.trim()) || e.title.trim()
        || e.matches("button,a") && (e.textContent.trim() || e.querySelector("img[alt]:not([alt=''])"))))
    check(!unnamed.length,"control and link names ("+unnamed.length+" possibly missing)")
    checks.push("Best practices")
    check(location.protocol==="https:","HTTPS")
    check(document.compatMode==="CSS1Compat","standards mode")
    check(!resources.some(r=>r.name.startsWith("http:")),"no insecure HTTP resources observed")
    check(!document.querySelector("object,embed"),"no plug-in embeds")
    checks.push("Search metadata")
    check(meta("description"),"description")
    check(!/\b(noindex|none)\b/i.test(meta("robots")||""),"no robots meta indexing block")
    check(document.querySelector("link[rel~=canonical][href]")?.href,"canonical URL")
    check(meta("viewport"),"mobile viewport")
    checks.push("Load speed · "+timing)
    if (lcp) check(lcp.startTime<=2500,"LCP within 2.5 s")
    if (ttfb) check(ttfb<=800,"first byte within 800 ms")
    checks.push(resources.length+" resources, "+resources.filter(r=>r.renderBlockingStatus==="blocking").length+" render blocking")
    return {summary:checks.join("\n")}
    """#

  static let performance = #"""
    const end = p.now(), start = duration ? Math.max(0,end-duration) : 0
    if (!duration && nav?.type!=="reload") throw Error()
    const during = e => e.startTime>=start && e.startTime<=end
    const requests = resources.filter(during)
    const tasks = read("longtask").filter(during)
    const frames = read("long-animation-frame").filter(during)
    const shifts = read("layout-shift").filter(during)
    const inputs = read("event").concat(read("first-input")).filter(during)
    const scripts = frames.flatMap(f=>Array.from(f.scripts))
    const source = e => (e.sourceURL || e.name || "inline").slice(0,180)
    const top = rows => rows.slice().sort((a,b)=>b.duration-a.duration).slice(0,3)
      .map(e=>ms(e.duration)+" "+source(e)).join(", ") || "none observed"
    let cls=0, first=0, last=0, score=0
    for (const e of shifts) {
      if (e.hadRecentInput) continue
      if (!score || e.startTime-last>=1000 || e.startTime-first>=5000) {
        score=0
        first=e.startTime
      }
      last=e.startTime
      score+=e.value
      cls=Math.max(cls,score)
    }
    const resource = lcp?.url && resources.find(r=>r.name===lcp.url)
    const phases = !lcp ? "" : resource ?
      ", resource wait "+ms(Math.max(0,resource.startTime-ttfb))+", fetch "+ms(resource.duration)+", render "+ms(Math.max(0,lcp.startTime-resource.responseEnd)) :
      ", after first byte "+ms(Math.max(0,lcp.startTime-ttfb))+" (no matching resource)"
    const summary = [
      "Navigation · "+timing+phases,
      "Window "+ms(end-start)+" · CLS "+cls.toFixed(3)+", max input delay "+ms(inputs.length ? Math.max(...inputs.map(e=>e.processingStart-e.startTime)) : undefined),
      "Long tasks "+tasks.length+" totaling "+ms(tasks.reduce((n,t)=>n+t.duration,0)),
      "Slow scripts (long frames) · "+top(scripts),
      "Slow requests · "+top(requests)
    ].join("\n")
    if (!save) return {summary}
    const traceEvents = [{pid:1,tid:1,ph:"M",ts:0,cat:"__metadata",name:"thread_name",args:{name:"CrRendererMain"}}]
    const entries = [...p.getEntries(),...tasks,...frames,...scripts,...shifts,...inputs,...read("largest-contentful-paint")]
    for (const e of entries.filter(during)) {
      const data=e.toJSON()
      traceEvents.push({pid:1,tid:1,ph:"X",cat:"blink.user_timing",name:e.entryType+" · "+source(e),
        ts:Math.round(e.startTime*1000),dur:Math.round(e.duration*1000),args:{data}})
    }
    return {summary,artifact:{traceEvents}}
    """#

  static func memory(_ raw: String, bytes: Double?, baseline: Int?) throws -> JSONValue {
    let response = try JSONValue.parseUnique(Data(raw.utf8))
    if let code = response["error"]?.string { throw ControlRefusal(rawValue: code) ?? .denied }
    guard let counts = response["value"], let elements = counts["elements"]?.int, elements >= 0 else {
      throw ControlRefusal.page_error
    }
    var result: JSONObject = ["elements": JSONValue(elements)]
    var total = "Tab memory unavailable"
    if let bytes, bytes >= 0, bytes < 9e15 {
      let count = Int(bytes)
      result["bytes"] = JSONValue(count)
      total = "Tab memory \(count) bytes"
      if let baseline { total += " (change \(count - baseline) bytes)" }
    }
    var listeners = "unavailable"
    if let n = counts["listeners"]?.int, n >= 0 {
      result["listeners"] = JSONValue(n)
      listeners = String(n)
    }
    result["summary"] = .string(total + "\nMain document elements \(elements) · Renderer JS listeners \(listeners)")
    return .object(result)
  }
}

final class RecordingFile {
  let fd: Int32

  private static let prefix = "recording-"

  private static func openDirectory(_ directory: URL) throws -> Int32 {
    let dir = open(directory.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard dir >= 0 else { throw ControlRefusal.recording_failed }
    var info = stat()
    guard fstat(dir, &info) == 0, info.st_uid == getuid(), info.st_mode == S_IFDIR | 0o700 else {
      close(dir)
      throw ControlRefusal.recording_failed
    }
    return dir
  }

  static func removeAbandoned(in directory: URL) {
    guard let dir = try? openDirectory(directory) else { return }
    defer { close(dir) }
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
    for name in names where name.hasPrefix(prefix) {
      var info = stat()
      guard UUID(uuidString: String(name.dropFirst(prefix.count))) != nil,
        fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_uid == getuid(),
        info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_size == 0 else { continue }
      unlinkat(dir, name, 0)
    }
  }

  init(in directory: URL) throws {
    let dir = try Self.openDirectory(directory)
    defer { close(dir) }
    let name = Self.prefix + UUID().uuidString
    let file = openat(dir, name, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard file >= 0 else { throw ControlRefusal.recording_failed }
    guard unlinkat(dir, name, 0) == 0, fchmod(file, 0o600) == 0 else {
      close(file)
      throw ControlRefusal.recording_failed
    }
    fd = file
  }

  deinit { close(fd) }

  var complete: Bool {
    var info = stat()
    return fstat(fd, &info) == 0 && info.st_nlink == 0 && info.st_mode == S_IFREG | 0o600 &&
      info.st_uid == getuid() && info.st_size > 0 && info.st_size <= 128 * 1024 * 1024
  }

  func send(_ data: Data, to socket: Int32) {
    var rights = (cmsghdr(cmsg_len: 0, cmsg_level: SOL_SOCKET, cmsg_type: SCM_RIGHTS), fd)
    rights.0.cmsg_len = socklen_t(MemoryLayout.size(ofValue: rights))
    withUnsafeMutableBytes(of: &rights) { control in
      data.withUnsafeBytes { bytes in
        var vector = iovec(iov_base: UnsafeMutableRawPointer(mutating: bytes.baseAddress), iov_len: bytes.count)
        withUnsafeMutablePointer(to: &vector) { pointer in
          var message = msghdr()
          message.msg_iov = pointer
          message.msg_iovlen = 1
          message.msg_control = control.baseAddress
          message.msg_controllen = socklen_t(control.count)
          _ = sendmsg(socket, &message, 0)
        }
      }
    }
  }
}
