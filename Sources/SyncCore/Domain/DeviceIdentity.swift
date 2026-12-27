import Foundation
import IOKit
import CryptoKit

public struct DeviceIdentity: Codable, Sendable, Hashable {
    public var id: String
    public var name: String

    public init(id: String, name: String) { self.id = id; self.name = name }
}

public enum DeviceIdentityResolver {
    /// Stable per-machine identifier derived from the hardware platform UUID.
    /// A short hash is stored in the library so the raw hardware id never leaves this Mac.
    public static func current() -> DeviceIdentity {
        DeviceIdentity(id: stableDeviceID(), name: Host.current().localizedName ?? "Mac")
    }

    public static func stableDeviceID() -> String {
        let raw = platformUUID() ?? fallbackHostIdentity()
        return "dev-" + SHA256Hex.hash(data: Data((raw + "|ai-conversation-sync").utf8)).prefix(16)
    }

    private static func platformUUID() -> String? {
        let matching = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard matching != 0 else { return nil }
        defer { IOObjectRelease(matching) }
        guard let value = IORegistryEntryCreateCFProperty(matching, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String, !value.isEmpty else { return nil }
        return value
    }

    private static func fallbackHostIdentity() -> String {
        let key = "fallbackMachineID"
        if let stored = UserDefaults.standard.string(forKey: key) { return stored }
        let generated = UUID().uuidString
        UserDefaults.standard.set(generated, forKey: key)
        return generated
    }
}

public enum SHA256Hex {
    private static let hex = Array("0123456789abcdef".utf8)

    public static func hash(data: Data) -> String {
        // Archive fingerprints and cache filenames use the same 64 lowercase ASCII bytes.
        let digest = SHA256.hash(data: data)
        var bytes = [UInt8]()
        bytes.reserveCapacity(SHA256.Digest.byteCount * 2)
        for value in digest {
            bytes.append(hex[Int(value >> 4)])
            bytes.append(hex[Int(value & 0x0f)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    public static func hash(string: String) -> String { hash(data: Data(string.utf8)) }
}
