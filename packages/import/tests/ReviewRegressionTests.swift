import CommonCrypto
import XCTest
@testable import SolaraLegacyImportCore

final class ReviewRegressionTests: XCTestCase {
  func testFirefoxPBEParameters() throws {
    func node(_ tag: UInt8, _ bytes: [UInt8] = [], _ children: [DER.Node] = []) -> DER.Node {
      DER.Node(tag: tag, content: Data(bytes), children: children)
    }
    func decrypt(_ rounds: [UInt8], _ tail: Int) throws -> Data {
      let prefix: [UInt8] = [42, 134, 72, 134, 247, 13, 1, 5]
      let params = node(48, [], [node(4, [1]), node(2, rounds), node(2, [32])])
      let kdf = node(48, [], [node(6, prefix + [12]), params])
      let cipher = node(48, [], [node(6), node(4, Array(repeating: 0, count: tail))])
      let algorithm = node(48, [], [node(6, prefix + [13]), node(48, [], [kdf, cipher])])
      let envelope = node(48, [], [algorithm, node(4, Array(repeating: 0, count: 16))])
      return try FirefoxLogins.decryptPBE(envelope, globalSalt: Data([1]), password: Data("fixture".utf8))
    }
    XCTAssertNoThrow(try decrypt([1], 14))
    let invalid: [([UInt8], Int)] = [([0], 14), ([0x0f, 0x42, 0x41], 14), ([1], 13), ([1], 15)]
    for (rounds, length) in invalid {
      XCTAssertThrowsError(try decrypt(rounds, length)) { error in
        guard case ImportError.unreadable = error else { return XCTFail("Expected unreadable parameters") }
      }
    }
  }

  func testFirefoxFieldIVError() throws {
    let malformed: [UInt8] = [48, 27, 4, 0, 48, 21, 6, 8, 42, 134, 72, 134, 247, 13, 3, 7, 4, 9]
    let field = Data(malformed + Array(repeating: 0, count: 9) + [4, 0]).base64EncodedString()
    XCTAssertThrowsError(try FirefoxLogins.decryptField(field, key: Data(count: 24)))
  }

  func testCBCRequiresExactlyOneIVBlock() {
    for (algorithm, block, length) in [(kCCAlgorithmAES, kCCBlockSizeAES128, 16), (kCCAlgorithm3DES, kCCBlockSize3DES, 24)] {
      func encrypt(_ count: Int) -> Data? {
        AES.cbc(.encrypt, Data([1]), key: Data(0..<UInt8(length)), iv: Data(count: count),
                algorithm: CCAlgorithm(algorithm), blockSize: block)
      }
      XCTAssertNotNil(encrypt(block))
      XCTAssertNil(encrypt(block - 1))
      XCTAssertNil(encrypt(block + 1))
    }
  }

  func testZipSizeLimitsBeforeExtraction() throws {
    func directory(_ compressed: UInt32, _ expanded: UInt32, count: Int = 1) -> Data {
      var bytes = Data()
      for _ in 0..<count {
        var entry = Data(count: 46)
        entry.replaceSubrange(0..<4, with: [0x50, 0x4b, 1, 2])
        entry[10] = 8
        for i in 0..<4 {
          entry[20 + i] = UInt8(truncatingIfNeeded: compressed >> (i * 8))
          entry[24 + i] = UInt8(truncatingIfNeeded: expanded >> (i * 8))
        }
        bytes.append(entry)
      }
      var end = Data(count: 22)
      end.replaceSubrange(0..<4, with: [0x50, 0x4b, 5, 6])
      end[10] = UInt8(count)
      bytes.append(end)
      return bytes
    }
    let limit: UInt32 = 128 * 1024 * 1024
    XCTAssertEqual(try ZipArchive(directory(1, limit, count: 4)).entries.count, 4)
    for data in [directory(1, limit + 1), directory(limit + 1, 1), directory(1, .max)] {
      XCTAssertThrowsError(try ZipArchive(data)) { error in
        XCTAssertEqual(error as? ImportError, .unreadable("A file in the Safari export exceeds the 128 MiB import limit."))
      }
    }
    XCTAssertThrowsError(try ZipArchive(directory(1, limit, count: 5))) { error in
      XCTAssertEqual(error as? ImportError, .unreadable("The Safari export exceeds the 512 MiB import limit."))
    }
  }

  func testMozLz4SizeLimit() {
    for header: [UInt8] in [[1, 0, 0, 4], [255, 255, 255, 255]] {
      let data = Data("mozLz40\0".utf8) + Data(header + [0])
      XCTAssertThrowsError(try Firefox.decompressMozLz4(data)) { error in
        XCTAssertEqual(error as? ImportError, .unreadable("The browser session exceeds the 64 MiB import limit."))
      }
    }
  }

  func testMalformedFirefoxOriginAttributesDoNotTrap() {
    XCTAssertTrue(Firefox.originAttributes("^=").isolated)
    XCTAssertTrue(Firefox.originAttributes("^=1&userContextId=0").isolated)
    XCTAssertFalse(Firefox.originAttributes("").isolated)
  }

  func testNonV10EncryptedValuesAreUndecryptable() {
    let key = Fixtures.chromiumKey
    XCTAssertNil(ChromiumCrypto.decryptSecret(Data("v11garbage-but-printable".utf8), key: key))
    XCTAssertNil(ChromiumCrypto.decryptSecret(Data("v10".utf8) + Data([1, 2, 3]), key: key))
    XCTAssertNil(ChromiumCrypto.decryptSecret(Data("plain".utf8), key: key, hostKey: "example.com"))
  }

  private func record() -> [UInt8] {
    func le32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) } }
    let strings: [[UInt8]] = ["a.example", "n", "/", "v"].map { Array($0.utf8) + [0] }
    var offsets: [Int] = []
    var at = 56
    for s in strings {
      offsets.append(at)
      at += s.count
    }
    var r = le32(at) + le32(0) + le32(1) + le32(0)
    for o in offsets { r += le32(o) }
    r += [UInt8](repeating: 0, count: 8)
    r += withUnsafeBytes(of: (4_102_444_800.0 - 978_307_200).bitPattern.littleEndian, Array.init)
    r += withUnsafeBytes(of: (1_700_000_000.0 - 978_307_200).bitPattern.littleEndian, Array.init)
    return r + strings.flatMap { $0 }
  }

  private func file(offsets: (Int) -> [Int], records: Int) -> SecretBytes {
    func le32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) } }
    let rec = record()
    let table = 8 + 4 * offsets(0).count + 4
    var page: [UInt8] = [0, 0, 1, 0] + le32(offsets(0).count)
    for o in offsets(table) { page += le32(o) }
    page += [0, 0, 0, 0]
    for _ in 0..<records { page += rec }
    let size = page.count
    let header: [UInt8] = Array("cook".utf8) + [0, 0, 0, 1] + [UInt8(size >> 24 & 0xFF), UInt8(size >> 16 & 0xFF), UInt8(size >> 8 & 0xFF), UInt8(size & 0xFF)]
    return SecretBytes(header + page + [UInt8](repeating: 0, count: 8))
  }

  func testSafariRecordsMayNotOverlap() throws {
    let len = record().count
    let good = file(offsets: { t in [t, t + len] }, records: 2)
    XCTAssertEqual(try SafariCookies.parse(good).count, 2)
    let repeated = file(offsets: { t in [t, t] }, records: 1)
    XCTAssertThrowsError(try SafariCookies.parse(repeated))
  }

  func testEscapedSafariCardNumberIsMaskedAndSkipped() throws {
    var data = Data(#"{"payment_cards":[{"card_number":"4111\u0031111111111111","cardholder_name":"A"},{"card_number":"4111111111111111"}]}"#.utf8)
    let cards = try SafariExport.paymentCards(&data)
    XCTAssertEqual(cards.count, 1)
    XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("4111"))
    var hidden = Data(#"{"payment_cards":[{"card\u005fnumber":"4111111111111111"}]}"#.utf8)
    XCTAssertThrowsError(try SafariExport.paymentCards(&hidden))
  }

  private func arcSidebar(littleFirst: Bool) throws -> ArcSidebar {
    let little = """
    {"littleBrowser": {"_0": "temporary-space"}},
    {"spaces": ["temporary-space", {"id": "temporary-space", "profile": {"default": true}, "containerIDs": ["unpinned", "temporary-tabs"]}],
     "topAppsContainerIDs": [],
     "items": ["temporary-tabs", {"id": "temporary-tabs", "data": {"itemContainer": {}}, "childrenIds": [], "title": null}]}
    """
    let main = """
    {"global": {}},
    {"spaces": ["real-space", {"id": "real-space", "title": "Work", "profile": {"default": true}, "containerIDs": ["pinned", "pins"], "newContainerIDs": [{"pinned": {}}, "pins"]}],
     "topAppsContainerIDs": [{"default": true}, "favorites"],
     "items": [
       "pins", {"id": "pins", "data": {"itemContainer": {}}, "childrenIds": ["pinned-tab", "folder", "live", "bitbucket"], "title": null},
       "pinned-tab", {"id": "pinned-tab", "data": {"tab": {"savedURL": "https://example.com/pinned", "savedTitle": "Pinned page"}}, "childrenIds": [], "title": null},
       "folder", {"id": "folder", "data": {"list": {}}, "childrenIds": ["nested-tab"], "title": "Docs"},
       "nested-tab", {"id": "nested-tab", "data": {"tab": {"savedURL": "https://example.com/docs", "savedTitle": "Documentation"}}, "childrenIds": [], "title": null},
       "live", {"id": "live", "data": {"list": {"automaticLiveFolderData": {"source": {"github": {}}}}}, "childrenIds": ["pr"], "title": "Pull Requests"},
       "bitbucket", {"id": "bitbucket", "data": {"list": {"automaticLiveFolderData": {"source": {"bitbucket": {"github": "previous"}}}}}, "childrenIds": ["review-tab"], "title": "Reviews"},
       "review-tab", {"id": "review-tab", "data": {"tab": {"savedURL": "https://example.com/review", "savedTitle": "Review"}}, "childrenIds": [], "title": null},
       "pr", {"id": "pr", "data": {"tab": {"savedURL": "https://github.com/o/r/pull/1", "savedTitle": "PR"}}, "childrenIds": [], "title": null},
       "favorites", {"id": "favorites", "data": {"itemContainer": {}}, "childrenIds": ["favorite-tab"], "title": null},
       "favorite-tab", {"id": "favorite-tab", "data": {"tab": {"savedURL": "https://example.com/favorite", "savedTitle": "Favorite"}}, "childrenIds": [], "title": null}
     ]}
    """
    let containers = littleFirst ? "\(little),\n\(main)" : "\(main),\n\(little)"
    return try ArcSidebar.parse(Data("{\"version\": 1, \"sidebar\": {\"containers\": [\(containers)]}}".utf8))
  }

  func testArcSidebarReadsTheMainContainerWhateverItsPlace() throws {
    for littleFirst in [true, false] {
      let sidebar = try arcSidebar(littleFirst: littleFirst)
      XCTAssertEqual(sidebar.spaces.map(\.name), ["Work"], "Little Arc first: \(littleFirst)")
      XCTAssertEqual(sidebar.spaces.first?.pinned.reduce(0) { $0 + $1.linkCount }, 3)
      XCTAssertEqual(sidebar.favorites["Default"]?.map(\.url), ["https://example.com/favorite"])
      let live = sidebar.spaces.first?.pinned.filter { $0.role?.hasPrefix("live") == true }
      XCTAssertEqual(live?.map(\.role), ["liveGitHubPullRequests"])
      XCTAssertEqual(live?.map(\.title), ["Pull Requests"])
      XCTAssertEqual(live?.flatMap { $0.children ?? [] }, [])
      let reviews = sidebar.spaces.first?.pinned.first { $0.title == "Reviews" }
      XCTAssertNil(reviews?.role)
      XCTAssertEqual(reviews?.type, .folder)
      XCTAssertEqual(reviews?.children?.map(\.url), ["https://example.com/review"])
    }
  }
}
