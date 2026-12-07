// Ed25519 signing for in-app updates.
//
//   swift scripts/update-signing.swift generate            -> prints a new private key and its public key
//   UPDATE_SIGNING_KEY=<base64> swift scripts/update-signing.swift sign <file>
//                                                          -> prints the base64 signature of SHA-256(file)
//
// The app embeds the public key (Updater.updatePublicKey) and refuses any archive whose
// signature does not verify. Keep the private key out of the repository.
import CryptoKit
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(1)
}

let args = CommandLine.arguments.dropFirst()
switch args.first {
case "generate":
    let key = Curve25519.Signing.PrivateKey()
    print("private: \(key.rawRepresentation.base64EncodedString())")
    print("public:  \(key.publicKey.rawRepresentation.base64EncodedString())")
case "sign":
    guard let path = args.dropFirst().first else { fail("usage: sign <file>") }
    guard let encoded = ProcessInfo.processInfo.environment["UPDATE_SIGNING_KEY"],
          let raw = Data(base64Encoded: encoded.trimmingCharacters(in: .whitespacesAndNewlines)),
          let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw)
    else { fail("UPDATE_SIGNING_KEY is missing or invalid") }
    guard let data = FileManager.default.contents(atPath: path) else { fail("can't read \(path)") }
    let digest = Data(SHA256.hash(data: data))
    print(try! key.signature(for: digest).base64EncodedString())
default:
    fail("usage: update-signing.swift generate | sign <file>")
}
