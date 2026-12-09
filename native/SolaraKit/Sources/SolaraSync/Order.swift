import SolaraModel

public func assignPositions(_ existing: [String?]) throws -> [String] {
  try fractionalPositions(existing)
}

func assignPositions(_ existing: [String?], bookmarks: [(key: String, id: String)]?) throws -> [String] {
  try fractionalPositions(existing, bookmarks: bookmarks)
}
