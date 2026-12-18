import SolaraModel

public enum LegacySyncMetadata: Sendable, Equatable {
  case missing
  case admitted(JSONObject)
  case refused

  public init(_ read: DocumentRead) {
    switch read {
    case .missing, .contents(""):
      self = .missing
    case .contents(let text):
      guard let value = try? JSONValue.parseBookmark(text, strictSyntax: true), let saved = Self.admittedFields(value) else {
        self = .refused
        return
      }
      var types: JSONObject = [
        "bookmarks": true, "history": true, "tabs": true, "pinned": true, "passwords": true, "extensions": true, "settings": true,
      ]
      for (key, value) in spreadProperties(saved["types"]) { types[key] = value }
      var document: JSONObject = [
        "v": 1, "enabled": false, "folder": .null, "deviceId": .null, "clock": .null, "types": .object(types),
        "profiles": [:], "scopes": [:], "lastSyncedAt": .null, "setupAt": .null, "joining": false,
      ]
      for (key, value) in saved { document[key] = value }
      document["types"] = .object(types)
      document["scopes"] = [:]
      let removing = (saved["removing"]?.array ?? []).filter(validRemoval)
      document["removing"] = removing.isEmpty ? nil : .array(removing)
      self = .admitted(document)
    case .failure:
      self = .refused
    }
  }

  private static func admittedFields(_ value: JSONValue) -> JSONObject? {
    guard var fields = value.object else { return nil }
    if fields["checkpointFormat"] == 1, fields["enabled"] == true {
      if fields["v"] == 3 { fields["v"] = 1 }
      else if fields["v"] == 4 { fields["v"] = 2 }
      else { return nil }
    }
    return syncDocIsNewer(.object(fields)) ? nil : fields
  }

  public static func diskDocument(_ fields: JSONObject) -> JSONObject {
    var disk = fields
    if fields["enabled"] == true, fields["checkpointFormat"] == 1 {
      disk["v"] = fields["v"] == 2 ? 4 : 3
    } else {
      disk["checkpointFormat"] = nil
    }
    return disk
  }
}

private func spreadProperties(_ value: JSONValue?) -> JSONObject {
  if let object = value?.object { return object }
  if let array = value?.array { return JSONObject(array.enumerated().map { (String($0.offset), $0.element) }) }
  if let text = value?.string {
    return JSONObject(BookmarkString.units(text).enumerated().map {
      (String($0.offset), .string(BookmarkString.encode(units: [$0.element])))
    })
  }
  return [:]
}

public func syncDocIsNewer(_ saved: JSONValue) -> Bool {
  guard let object = saved.object else { return true }
  return object["v"] != 1 && !validBootstrap(object)
}

private func validBootstrap(_ doc: JSONObject) -> Bool {
  guard doc["v"] == 2, let stopGeneration = safeGeneration(doc["stopGeneration"]),
    let bootstrap = doc["bootstrap"]?.object, safeGeneration(bootstrap["generation"]) != nil,
    let phase = bootstrap["phase"]?.string,
    ["awaiting-profile", "binding-persisted", "applying", "ready", "onboarding-completed", "stopped"].contains(phase)
  else { return false }

  if phase == "stopped" {
    guard doc["enabled"] == false, doc["joining"] == false, stopGeneration > 0 else { return false }
    if doc["installation"] == nil { return bootstrap["transaction"] == .null && doc["joinTransaction"] == nil }
  }

  guard let installation = doc["installation"]?.object, validInstallation(installation),
    doc["joinTransaction"] == installation["transaction"], bootstrap["transaction"] == installation["transaction"],
    bootstrap["generation"] == installation["generation"], doc["deviceId"] == installation["deviceId"]
  else { return false }
  if phase == "stopped" { return stopGeneration > installation["stopGeneration"]!.number! }
  guard doc["folder"] == installation["folder"] else { return false }

  guard doc["enabled"] == true, doc["stopGeneration"] == installation["stopGeneration"],
    doc["joining"] == .bool(phase != "ready" && phase != "onboarding-completed")
  else { return false }
  guard let checkpoint = bootstrap["checkpoint"] else { return phase == "awaiting-profile" }
  guard let name = checkpoint["name"]?.string, nonempty(checkpoint["digest"]) else { return false }
  let prefix = "sync-bootstrap-\(installation["transaction"]!.string!)-"
  guard name.jsStartsWith(prefix), name.jsEndsWith(".nns") else { return false }
  let sequence = name.jsSlice(prefix.jsLength, -4).utf8
  return sequence.first.map { (49...57).contains($0) } == true && sequence.allSatisfy { (48...57).contains($0) }
}

private func validInstallation(_ installation: JSONObject) -> Bool {
  guard asciiHex(installation["transaction"], count: 64), asciiHex(installation["cid"], count: 32),
    ["folder", "folderIdentity", "deviceId", "priorState"].allSatisfy({ nonempty(installation[$0]) }),
    installation["account"] == installation["deviceId"],
    let generation = safeGeneration(installation["generation"]), generation > 0,
    safeGeneration(installation["stopGeneration"]) != nil
  else { return false }
  return (installation["phase"] == "prepared" || installation["phase"] == "key-saved")
    && (installation["route"] == "settings" || installation["route"] == "onboarding")
}

private func asciiHex(_ value: JSONValue?, count: Int) -> Bool {
  guard let text = value?.string, text.utf8.count == count else { return false }
  return text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}

private func safeGeneration(_ value: JSONValue?) -> Double? {
  guard let number = value?.number, number >= 0, number <= 9_007_199_254_740_991, number.rounded() == number else { return nil }
  return number
}

private func nonempty(_ value: JSONValue?) -> Bool { !(value?.string?.isEmpty ?? true) }

private func validRemoval(_ value: JSONValue) -> Bool {
  guard let root = value["root"]?.string, let ids = value["ids"]?.array, let stamps = value["h"]?.object else { return false }
  return ids.contains(.string(root)) && ids.allSatisfy { id in
    guard let key = id.string else { return false }
    return stamps[key]?.string != nil
  }
}
