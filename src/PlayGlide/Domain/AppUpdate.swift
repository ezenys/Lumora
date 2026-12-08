import Foundation

/// Strict SemVer 2.0.0 representation for release comparison (e.g. `v1.5.1`, `1.6.0-beta.1`).
struct SemanticVersion: Sendable, Equatable, Hashable, Comparable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int
    let prerelease: [String]

    init(major: Int, minor: Int, patch: Int, prerelease: [String] = []) {
        self.major = max(0, major)
        self.minor = max(0, minor)
        self.patch = max(0, patch)
        self.prerelease = prerelease
    }

    init?(parsing raw: String) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("v") || text.hasPrefix("V") {
            text.removeFirst()
        }
        if let plus = text.firstIndex(of: "+") {
            text = String(text[..<plus])
        }
        guard !text.isEmpty else { return nil }
        let corePart: String
        let prereleasePart: [String]
        if let dash = text.firstIndex(of: "-") {
            corePart = String(text[..<dash])
            let suffix = String(text[text.index(after: dash)...])
            let parts = suffix.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty }) else { return nil }
            prereleasePart = parts
        } else {
            corePart = text
            prereleasePart = []
        }
        let numbers = corePart.split(separator: ".", omittingEmptySubsequences: false)
        guard numbers.count == 2 || numbers.count == 3 else { return nil }
        guard let major = Int(numbers[0]), major >= 0,
            let minor = Int(numbers[1]), minor >= 0
        else { return nil }
        let patch: Int
        if numbers.count == 3 {
            guard let parsedPatch = Int(numbers[2]), parsedPatch >= 0 else { return nil }
            patch = parsedPatch
        } else {
            patch = 0
        }
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = prereleasePart
    }

    var description: String {
        let base = "\(major).\(minor).\(patch)"
        return prerelease.isEmpty ? base : "\(base)-\(prerelease.joined(separator: "."))"
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        if lhs.prerelease.isEmpty && rhs.prerelease.isEmpty { return false }
        if lhs.prerelease.isEmpty { return false }
        if rhs.prerelease.isEmpty { return true }
        for (left, right) in zip(lhs.prerelease, rhs.prerelease) where left != right {
            switch (Int(left), Int(right)) {
            case (let l?, let r?):
                return l < r
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return left < right
            }
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

struct AppVersionInfo: Sendable, Equatable {
    let marketingVersion: String
    let buildNumber: String
    let semanticVersion: SemanticVersion?

    static let semanticVersionInfoKey = "PlayGlideSemanticVersion"

    static var current: Self {
        from(infoDictionary: Bundle.main.infoDictionary)
    }

    static func from(infoDictionary info: [String: Any]?) -> Self {
        let marketing = (info?["CFBundleShortVersionString"] as? String)?.trimmingCharacters(
            in: .whitespacesAndNewlines)
        let semanticRaw = (info?[semanticVersionInfoKey] as? String)?.trimmingCharacters(
            in: .whitespacesAndNewlines)
        let build = (info?["CFBundleVersion"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedMarketing = (marketing?.isEmpty == false ? marketing! : "1.5.1")
        let resolvedBuild = (build?.isEmpty == false ? build! : "1")
        let parsedSemantic =
            semanticRaw.flatMap { $0.isEmpty ? nil : SemanticVersion(parsing: $0) }
            ?? SemanticVersion(parsing: resolvedMarketing)
        return Self(
            marketingVersion: resolvedMarketing,
            buildNumber: resolvedBuild,
            semanticVersion: parsedSemantic)
    }

    var displayLabel: String {
        let raw = semanticVersion?.description ?? marketingVersion
        let prefix = raw.hasPrefix("v") ? raw : "v\(raw)"
        return BuildFeatures.developmentTools ? "\(prefix) (dev)" : prefix
    }
}

struct AvailableReleaseUpdate: Sendable, Equatable {
    let version: SemanticVersion
    let tagName: String
    let title: String
    let releaseURL: URL
    let notesSummary: String?
    /// Lumora: direct link to the zipped app bundle for one-click install.
    var downloadURL: URL? = nil
}

enum UpdateCheckStatus: Sendable, Equatable {
    case idle
    case checking
    case upToDate
    case available(AvailableReleaseUpdate)
    case failed(AppText)

    var availableUpdate: AvailableReleaseUpdate? {
        if case .available(let update) = self { return update }
        return nil
    }
}

struct ReleaseUpdateChecker: Sendable {
    static let repositoryPath = "ezenys/Lumora-releases"
    static let latestReleaseAPIURL = URL(string: "https://api.github.com/repos/\(repositoryPath)/releases/latest")!
    static let releasesPageURL = URL(string: "https://github.com/\(repositoryPath)/releases/latest")!
    static let automaticCheckInterval: TimeInterval = 60 * 60
    static let lastCheckKey = "com.eliosxie.PlayGlide.lastUpdateCheckAt"
    static let dismissedTagKey = "com.eliosxie.PlayGlide.dismissedUpdateTag"

    private struct GitHubReleasePayload: Decodable {
        let tagName: String
        let name: String?
        let htmlURL: String?
        let draft: Bool?
        let prerelease: Bool?
        let body: String?
        let assets: [Asset]?

        struct Asset: Decodable {
            let name: String
            let browserDownloadURL: String

            enum CodingKeys: String, CodingKey {
                case name
                case browserDownloadURL = "browser_download_url"
            }
        }

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case name
            case htmlURL = "html_url"
            case draft
            case prerelease
            case body
            case assets
        }
    }

    static let isDisabledByEnvironment =
        ProcessInfo.processInfo.environment["PLAYGLIDE_DISABLE_UPDATE_CHECK"] == "1"

    static func shouldRunAutomaticCheck(lastCheckedAt: Date?, now: Date = Date()) -> Bool {
        guard !isDisabledByEnvironment else { return false }
        guard let lastCheckedAt else { return true }
        return now.timeIntervalSince(lastCheckedAt) >= automaticCheckInterval
    }

    static func parseRelease(
        data: Data, currentVersion: SemanticVersion
    ) throws -> AvailableReleaseUpdate? {
        let payload = try JSONDecoder().decode(GitHubReleasePayload.self, from: data)
        guard payload.draft != true, payload.prerelease != true else { return nil }
        guard let remoteVersion = SemanticVersion(parsing: payload.tagName) else { return nil }
        guard remoteVersion > currentVersion else { return nil }
        let releaseURL = validatedReleaseURL(payload.htmlURL) ?? releasesPageURL
        let cleanTitle =
            payload.name?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "Lumora \(payload.tagName)"
        let summary = payload.body?
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty && !$0.hasPrefix("#") })
        let zipAsset = payload.assets?.first { $0.name.hasSuffix(".zip") && $0.name.hasPrefix("Lumora") }
        return AvailableReleaseUpdate(
            version: remoteVersion,
            tagName: payload.tagName,
            title: cleanTitle,
            releaseURL: releaseURL,
            notesSummary: summary,
            downloadURL: validatedReleaseURL(zipAsset?.browserDownloadURL))
    }

    static func validatedReleaseURL(_ raw: String?) -> URL? {
        guard let raw, let url = URL(string: raw),
            url.scheme?.lowercased() == "https",
            url.host?.lowercased() == "github.com",
            url.user == nil, url.password == nil
        else { return nil }
        let components = url.pathComponents
        guard !components.contains(".."), !components.contains(".") else { return nil }
        let normalizedPath = url.standardized.path
        let releasesPrefix = "/\(repositoryPath)/releases"
        guard normalizedPath == releasesPrefix || normalizedPath.hasPrefix("\(releasesPrefix)/") else {
            return nil
        }
        return url
    }

    static func fetchLatestRelease(
        current: AppVersionInfo = .current
    ) async -> UpdateCheckStatus {
        guard let currentSemVer = current.semanticVersion else { return .upToDate }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 10
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: latestReleaseAPIURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Lumora/\(current.marketingVersion)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return .failed(AppText("检查更新失败，请稍后重试", "Could not check for updates. Try again later."))
            }
            if let update = try parseRelease(data: data, currentVersion: currentSemVer) {
                return .available(update)
            }
            return .upToDate
        } catch {
            return .failed(AppText("无法连接更新服务器", "Unable to reach the update server."))
        }
    }
}

extension String {
    fileprivate var nilIfEmpty: String? { isEmpty ? nil : self }
}
