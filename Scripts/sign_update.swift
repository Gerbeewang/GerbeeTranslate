// Run with: swift Scripts/sign_update.swift --generate-key | <path-to-dmg>
// The private key stays on the release machine. Only the raw 64-byte signature is published.
import CryptoKit
import Foundation
import Darwin

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("error: " + message + "\n").utf8))
    exit(1)
}

let fm = FileManager.default
let directory = fm.homeDirectoryForCurrentUser.appendingPathComponent(".gerbee-signing")
let keyFile = directory.appendingPathComponent("GerbeeTranslate-updates.ed25519")
guard CommandLine.arguments.count == 2 else { fail("Provide --generate-key or a DMG path.") }
let argument = CommandLine.arguments[1]
do {
    if argument == "--generate-key" {
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let key = Curve25519.Signing.PrivateKey()
        umask(0o077)
        try key.rawRepresentation.write(to: keyFile, options: .withoutOverwriting)
        print("Update public key: \(key.publicKey.rawRepresentation.base64EncodedString())")
        print("Back up the private key securely outside the repository. Never publish it.")
    } else {
        let attributes = try fm.attributesOfItem(atPath: keyFile.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let permissions = attributes[.posixPermissions] as? Int, permissions & 0o077 == 0 else {
            fail("The private key must be an owner-only file.")
        }
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(contentsOf: keyFile))
        let source = try String(contentsOfFile: "GerbeeTranslate/Core/UpdateInstaller.swift", encoding: .utf8)
        guard source.contains("let signingKey = \"\(key.publicKey.rawRepresentation.base64EncodedString())\"") else {
            fail("The signing key does not match this application.")
        }
        let image = URL(fileURLWithPath: argument)
        guard image.pathExtension == "dmg" else { fail("Expected a DMG file.") }
        let data = try Data(contentsOf: image, options: .mappedIfSafe)
        let signature = try key.signature(for: data)
        guard key.publicKey.isValidSignature(signature, for: data) else { fail("Signature verification failed.") }
        try signature.write(to: image.appendingPathExtension("sig"), options: .atomic)
        print("Signed \(image.lastPathComponent)")
    }
} catch {
    fail(error.localizedDescription)
}
