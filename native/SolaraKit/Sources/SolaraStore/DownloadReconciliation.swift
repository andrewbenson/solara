import SolaraModel

private struct DownloadStart: Hashable {
  let time: Double
  let url: String

  init?(_ download: Download) {
    guard let time = download.startTime, !download.url.isEmpty else { return nil }
    self.time = time
    url = download.url
  }
}

extension Session {
  public func receiveDownload(_ download: Download, replay: Bool) {
    let profile = download.profile ?? ""
    guard !downloadWasRemoved(download.id),
      download.isPrivate || !state.orphanedProfileData.contains(where: { $0.jsEquals(profile) }) else { return }
    let hasLiveEvent = memory.engineDownloadEvents[download.id] == .live
    if !replay || state.downloads.contains(where: { $0.id == download.id }) {
      let present = download.isChromiumDownload ? !replay && !hasLiveEvent : (replay ? false : nil)
      upsertDownload(download, present: present)
    } else {
      _ = reconcileEngineDownloads([download], profile: profile, launchTime: .infinity)
    }
    if download.isChromiumDownload { memory.engineDownloadEvents[download.id] = hasLiveEvent || !replay ? .live : .replay }
  }

  func downloadWasRemoved(_ id: String) -> Bool {
    memory.removedDownloads.contains(id) || state.removedDownloadIDs.contains(id)
  }

  public func reconcileEngineDownloads(_ listed: [Download], profile: String, launchTime: Double) -> Bool {
    var next = state
    guard !next.orphanedProfileData.contains(where: { $0.jsEquals(profile) }) else { return false }
    func belongs(_ download: Download) -> Bool {
      !download.isPrivate && (download.profile ?? "").jsEquals(profile)
    }
    let available = listed.filter { belongs($0) && $0.isChromiumDownload }
    let byID = Dictionary(available.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let byStart = Dictionary(grouping: byID.values, by: DownloadStart.init)
    var occupied = Set(next.downloads.map(\.id))
    var pending = false
    next.downloads = next.downloads.compactMap { prior in
      guard belongs(prior), prior.startTime != nil, memory.engineDownloadEvents[prior.id] == nil else { return prior }
      if let update = byID[prior.id] { return update }
      if prior.id.hasPrefix("saved-"), let start = DownloadStart(prior),
        let matches = byStart[start], matches.count == 1, let match = matches.first {
        if downloadWasRemoved(match.id) || occupied.contains(match.id) { return nil }
        if memory.engineDownloadEvents[match.id] == nil {
          occupied.insert(match.id)
          return match
        }
      }
      if prior.isChromiumDownload || prior.id.hasPrefix("saved-") { pending = true }
      return prior
    }
    for download in available where !occupied.contains(download.id) && memory.engineDownloadEvents[download.id] == nil {
      guard !downloadWasRemoved(download.id), let start = download.startTime, start >= launchTime else { continue }
      occupied.insert(download.id)
      insertDownload(download, into: &next.downloads)
    }
    trimDownloads(&next)
    set(next)
    return pending
  }
}
