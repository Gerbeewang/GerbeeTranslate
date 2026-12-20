import Foundation
import CryptoKit

// Pass a signed release image and its .sig sibling. No installation or network access.
@main
struct UpdateTests {
    static func reject(_ body: () throws -> Void) {
        do { try body(); fatalError("Expected rejection") }
        catch is UpdateError { return }
        catch { fatalError("Unexpected failure: \(error)") }
    }

    static func main() throws {
        let image = URL(fileURLWithPath: CommandLine.arguments[1])
        let signature = try Data(contentsOf: image.appendingPathExtension("sig"))
        let data = try Data(contentsOf: image)
        let digest = "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let asset = UpdateRelease.Asset(name: image.lastPathComponent, size: Int64(data.count), digest: digest, state: "uploaded")
        let sig = UpdateRelease.Asset(name: asset.name + ".sig", size: Int64(signature.count), digest: nil, state: "uploaded")
        let version = String(asset.name.dropFirst("GerbeeTranslate-".count).dropLast("-arm64.dmg".count))
        func release(_ tag: String, draft: Bool = false, preview: Bool = false) -> UpdateRelease {
            UpdateRelease(tagName: tag, draft: draft, prerelease: preview, assets: [asset, sig])
        }
        let newer = try release("v1.10.1").compare(to: "1.9.9")
        let older = try release("v1.1.0").compare(to: "1.1.1")
        let same = try release("v1.2.0").compare(to: "1.2")
        precondition(newer == .orderedDescending && older == .orderedAscending && same == .orderedSame)
        for tag in ["v", "v1..2", "v1.1.0-beta", "v../1", "v1.2.3/other", "v1.0.0.1"] {
            reject { _ = try release(tag).compare(to: "1.0") }
        }
        reject { _ = try release("v9.0.0", draft: true).compare(to: "1.0") }
        reject { _ = try release("v9.0.0", preview: true).compare(to: "1.0") }
        reject { _ = try release("v0.0.0").package() }
        reject { _ = try UpdateRelease(tagName: "v" + version, draft: false, prerelease: false, assets: [asset]).package() }
        let valid = try release("v" + version).package()
        try UpdateInstaller.verify(image: image, signature: signature, asset: valid)
        var invalid = signature
        invalid[0] ^= 1
        reject { try UpdateInstaller.verify(image: image, signature: invalid, asset: valid) }
        let wrong = UpdateRelease.Asset(name: asset.name, size: asset.size, digest: "sha256:0000", state: "uploaded")
        reject { try UpdateInstaller.verify(image: image, signature: signature, asset: wrong) }
        print("PASS \(version): numeric ordering, invalid tags, draft/prerelease, missing assets, release signature and SHA-256")
    }
}
