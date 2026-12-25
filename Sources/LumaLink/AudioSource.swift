import ScreenCaptureKit

struct AudioSource: Identifiable, Hashable {
    let id: String
    let name: String

    static func grouped(_ apps: [SCRunningApplication]) -> [String: [SCRunningApplication]] {
        Dictionary(grouping: apps.filter {
            !$0.bundleIdentifier.isEmpty && $0.bundleIdentifier != Bundle.main.bundleIdentifier
                && $0.processID != ProcessInfo.processInfo.processIdentifier
        }, by: \.bundleIdentifier)
    }

    init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

extension AudioRelay {
    static func availableSources() async throws -> [AudioSource] {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        try Task.checkCancellation()
        return AudioSource.grouped(content.applications).map { id, apps in
            let names = apps.map(\.applicationName).filter { !$0.isEmpty }.sorted()
            return AudioSource(id: id, name: id == "com.apple.Safari" ? "Safari" : names.first ?? id)
        }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
}
