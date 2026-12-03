import SolaraModel

public func syncCanonical(_ value: JSONValue) -> String {
  sortedKeys(value).text()
}

func sortedKeys(_ value: JSONValue, by precedes: (String, String) -> Bool = jsKeyPrecedes) -> JSONValue {
  switch value {
  case .array(let items): return .array(items.map { sortedKeys($0, by: precedes) })
  case .object(let object):
    var out = JSONObject()
    for key in object.keys.sorted(by: precedes) { out[key] = sortedKeys(object[key]!, by: precedes) }
    return .object(out)
  default: return value
  }
}
