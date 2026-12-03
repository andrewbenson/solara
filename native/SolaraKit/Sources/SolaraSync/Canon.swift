import SolaraModel

public func syncCanonical(_ value: JSONValue) -> String {
  sortedKeys(value).text()
}

func sortedKeys(_ value: JSONValue, by precedes: (String, String) -> Bool = jsKeyPrecedes, omittingPrototype: Bool = false) -> JSONValue {
  switch value {
  case .array(let items): return .array(items.map { sortedKeys($0, by: precedes, omittingPrototype: omittingPrototype) })
  case .object(let object):
    var out = JSONObject()
    for key in object.keys.sorted(by: precedes) where !omittingPrototype || key != "__proto__" {
      out[key] = sortedKeys(object[key]!, by: precedes, omittingPrototype: omittingPrototype)
    }
    return .object(out)
  default: return value
  }
}
