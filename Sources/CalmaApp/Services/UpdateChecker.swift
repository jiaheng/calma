import CalmaKit
import Foundation

/// Optional, off-by-default check against GitHub Releases. The only network request Calma ever makes.
@MainActor
final class UpdateChecker: ObservableObject {
    static let enabledKey = "checkForUpdates"

    enum Result: Equatable {
        case idle
        case checking
        case upToDate
        case available(version: String, url: URL)
        case failed(String)
    }

    @Published private(set) var result: Result = .idle

    func checkNow() {
        result = .checking
        guard let url = URL(string: "https://api.github.com/repos/\(CalmaPaths.repository)/releases/latest") else { return }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 10

        Task {
            do {
                let (data, _) = try await URLSession.shared.data(for: request)
                struct Release: Decodable {
                    let tagName: String
                    let htmlURL: String
                    enum CodingKeys: String, CodingKey { case tagName = "tag_name", htmlURL = "html_url" }
                }
                let release = try JSONDecoder().decode(Release.self, from: data)
                let latest = release.tagName.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
                if Self.isNewer(latest, than: CalmaVersion.current), let page = URL(string: release.htmlURL) {
                    result = .available(version: latest, url: page)
                } else {
                    result = .upToDate
                }
            } catch {
                result = .failed(error.localizedDescription)
            }
        }
    }

    /// SemVer-style comparison: `0.2.0` is newer than `0.2.0-rc.1`, which is newer than `0.1.1`.
    static func isNewer(_ candidate: String, than current: String) -> Bool {
        func split(_ version: String) -> (core: [Int], prerelease: String?) {
            let parts = version.split(separator: "-", maxSplits: 1)
            let core = (parts.first ?? "").split(separator: ".").map { Int($0) ?? 0 }
            return (core, parts.count > 1 ? String(parts[1]) : nil)
        }
        let a = split(candidate), b = split(current)
        for index in 0..<max(a.core.count, b.core.count) {
            let x = index < a.core.count ? a.core[index] : 0
            let y = index < b.core.count ? b.core[index] : 0
            if x != y { return x > y }
        }
        switch (a.prerelease, b.prerelease) {
        case (nil, .some): return true
        case let (.some(x), .some(y)): return x.compare(y, options: .numeric) == .orderedDescending
        default: return false
        }
    }
}
