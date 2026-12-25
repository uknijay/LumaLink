import CoreGraphics
import Foundation
import VirtualKit

/// A connection owns this object across capture restarts and network outages.
/// The identity must include the persistent receiver and destination display IDs.
@MainActor
final class VirtualScreen {
    private let lease: LLDisplayLease
    static var isSupported: Bool { LLDisplayLease.available() }
    var displayID: CGDirectDisplayID { lease.displayID }
    var isOnline: Bool { CGDisplayIsOnline(displayID) != 0 }

    // FNV-1a is deterministic across processes, unlike Swift's hashValue.
    // This serial identifies a display for placement only, never for pairing.
    static func serial(for identity: String) -> UInt32 {
        let hash = identity.utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 }
        return max(1, hash)
    }

    init(name: String, identity: String, width: Int, height: Int,
         refreshRate: Double = 60, hiDPI: Bool = true) throws {
        guard let w = UInt32(exactly: width), let h = UInt32(exactly: height), !identity.isEmpty else {
            throw NSError(domain: "LumaLink.VirtualKit", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Missing display identity or invalid display size."
            ])
        }
        let label = String(name.prefix(80))
        lease = try LLDisplayLease(name: label.isEmpty ? "LumaLink" : label,
                                   serial: Self.serial(for: identity), width: w, height: h,
                                   refresh: refreshRate, retina: hiDPI)
    }
}
