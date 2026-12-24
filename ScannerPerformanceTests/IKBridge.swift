import Foundation
@testable import ImporterKit

/// Compiled as its own module against a `-enable-testing` ImporterKit build, so the probe can
/// reach the kit's internal helpers (its redactor, digest helpers and builder) for
/// measurement and for before/after equivalence. Nothing here is linked into the app.
public enum IKBridge {
    /// The kit's redactor, under a name that does not collide with the archive layer's.
    public static func kitRedact(_ text: String) -> (text: String, count: Int) { Redactor().redact(text) }
    public static func kitHex(_ data: Data) -> String { DigestHelper.hex(data) }
    public static func kitStableID(_ part: String) -> String { DigestHelper.stableID(part) }
    public static func kitStableID(_ first: String, _ second: String, _ third: String) -> String {
        DigestHelper.stableID(first, second, third)
    }
    public static func kitAnyText(_ value: JSONValue) -> String? { value.anyText }
    public static func kitJSONValue(_ data: Data) -> JSONValue { JSONValue(data: data) }

}
