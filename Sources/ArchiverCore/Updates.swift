import Foundation

/// One published version, from the releases feed (GitHub's releases API format).
public struct ReleaseInfo: Equatable, Sendable {
    public var version: String
    public var name: String
    public var notes: String
    public var page: URL
    public var prerelease: Bool
}

/// Update checks (G-A9.14, G-A11.23, G-A13.28). The app only tells: it never downloads or installs by itself
/// (the app is not notarised, so a download opens the release page in the browser).
public enum UpdateCheck {
    /// Set by tests: a feed address that doesn't come from Info.plist.
    nonisolated(unsafe) public static var feedOverride: URL?

    public static var feedURL: URL? {
        if let feedOverride { return feedOverride }
        return (AppIdentity.info["ArchiverUpdateFeedURL"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }
    }

    /// Releases in the feed; drafts are left out. Accepts a list or a single release.
    public static func parse(_ data: Data) -> [ReleaseInfo] {
        let json = try? JSONSerialization.jsonObject(with: data)
        let list = (json as? [[String: Any]]) ?? ((json as? [String: Any]).map { [$0] } ?? [])
        return list.compactMap { r in
            guard r["draft"] as? Bool != true, let tag = r["tag_name"] as? String,
                  let page = (r["html_url"] as? String).flatMap(URL.init(string:)) else { return nil }
            return ReleaseInfo(version: tag.hasPrefix("v") ? String(tag.dropFirst()) : tag,
                               name: (r["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? tag,
                               notes: r["body"] as? String ?? "", page: page, prerelease: r["prerelease"] as? Bool ?? false)
        }
    }

    /// "1.10.0" > "1.9.2"; "1.0.0" > "1.0.0-beta.2"; a leading "v" is ignored.
    public static func compare(_ a: String, _ b: String) -> ComparisonResult {
        func split(_ v: String) -> ([Int], String) {
            let s = v.hasPrefix("v") ? String(v.dropFirst()) : v
            let parts = s.split(separator: "-", maxSplits: 1)
            let nums = (parts.first ?? "").split(separator: ".").map { Int($0) ?? 0 }
            return (nums, parts.count > 1 ? String(parts[1]) : "")
        }
        let (na, pa) = split(a), (nb, pb) = split(b)
        for i in 0..<max(na.count, nb.count) {
            let x = i < na.count ? na[i] : 0, y = i < nb.count ? nb[i] : 0
            if x != y { return x < y ? .orderedAscending : .orderedDescending }
        }
        if pa == pb { return .orderedSame }
        if pa.isEmpty { return .orderedDescending }
        if pb.isEmpty { return .orderedAscending }
        return pa.compare(pb, options: .numeric)
    }

    /// The newest release worth telling about, or nil.
    public static func newest(_ releases: [ReleaseInfo], current: String, includePrereleases: Bool, skipped: String) -> ReleaseInfo? {
        releases
            .filter { includePrereleases || !$0.prerelease }
            .filter { compare($0.version, current) == .orderedDescending && $0.version != skipped }
            .max { compare($0.version, $1.version) == .orderedAscending }
    }

    /// Whether the automatic check is due (once a day).
    public static func isDue(last: Double, now: Date = Date()) -> Bool { now.timeIntervalSince1970 - last > 86_400 }
}
