import CryptoKit
import Foundation

func fail(_ s: String) -> Never { FileHandle.standardError.write((s + "\n").data(using: .utf8)!); exit(2) }
let args = CommandLine.arguments
switch (args.count > 1 ? args[1] : "", args.count) {
case ("verify-feed", 4):
  let marker = Data("<!-- sparkle-signatures:\n".utf8)
  guard let data = FileManager.default.contents(atPath: args[2]),
        let block = data.range(of: marker),
        let raw = Data(base64Encoded: args[3]),
        let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw)
  else { fail("Missing Sparkle feed signature or invalid public key") }
  let content = data.prefix(upTo: block.lowerBound)
  let trailer = String(decoding: data[block.upperBound...], as: UTF8.self)
  let fields = trailer.components(separatedBy: "\n")
  guard fields.count == 4, fields[0].hasPrefix("edSignature: "),
        let signature = Data(base64Encoded: String(fields[0].dropFirst("edSignature: ".count))),
        fields[1] == "length: \(content.count)", fields[2] == "-->", fields[3].isEmpty,
        key.isValidSignature(signature, for: content)
  else { fail("Invalid Sparkle feed signature or length") }
case ("verify", 5):
  guard let data = FileManager.default.contents(atPath: args[2]), let signature = Data(base64Encoded: args[3]),
        let raw = Data(base64Encoded: args[4]), let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw)
  else { fail("verify: unreadable file, signature or key") }
  exit(key.isValidSignature(signature, for: data) ? 0 : 1)
case ("generate", 3):
  let key = Curve25519.Signing.PrivateKey()
  FileManager.default.createFile(atPath: args[2], contents: key.rawRepresentation.base64EncodedData(), attributes: [.posixPermissions: 0o600])
  print(key.publicKey.rawRepresentation.base64EncodedString())
case ("sign", 4):
  guard let data = FileManager.default.contents(atPath: args[2]),
        let stored = FileManager.default.contents(atPath: args[3]), let raw = Data(base64Encoded: stored),
        let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw), let signature = try? key.signature(for: data)
  else { fail("sign: unreadable file or key") }
  print(signature.base64EncodedString())
default:
  fail("usage: ed25519 verify-feed <file> <public key> | verify <file> <signature> <public key> | generate <key file> | sign <file> <key file>")
}
