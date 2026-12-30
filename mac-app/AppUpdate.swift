import CryptoKit
import Foundation

struct AppVersion: Comparable, CustomStringConvertible {
    let numbers: [Int]
    let prerelease: [String]

    init?(_ text: String) {
        let trimmed = text.hasPrefix("v") ? String(text.dropFirst()) : text
        let parts = trimmed.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let numberFields = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        let parsed = numberFields.compactMap { Int($0) }
        guard !parsed.isEmpty, parsed.count == numberFields.count else { return nil }
        numbers = parsed + Array(repeating: 0, count: max(0, 3 - parsed.count))
        prerelease = parts.count > 1 ? parts[1].split(separator: ".").map(String.init) : []
    }

    var description: String {
        let base = numbers.map(String.init).joined(separator: ".")
        return prerelease.isEmpty ? base : base + "-" + prerelease.joined(separator: ".")
    }

    static func < (a: AppVersion, b: AppVersion) -> Bool {
        if a.numbers != b.numbers { return a.numbers.lexicographicallyPrecedes(b.numbers) }
        if a.prerelease.isEmpty || b.prerelease.isEmpty { return !a.prerelease.isEmpty && b.prerelease.isEmpty }
        return a.prerelease.lexicographicallyPrecedes(b.prerelease) { x, y in
            switch (Int(x), Int(y)) {
            case let (m?, n?): m < n
            case (_?, nil): true
            case (nil, _?): false
            case (nil, nil): x < y
            }
        }
    }
}

struct ReleaseAsset: Decodable, Equatable {
    let name: String
    let size: Int
    let digest: String?
    let browserDownloadUrl: URL

    var isOnGitHub: Bool {
        browserDownloadUrl.scheme == "https" && browserDownloadUrl.host == "github.com"
    }
}

struct Release: Decodable, Equatable {
    let tagName: String
    let name: String?
    let body: String?
    let htmlUrl: URL
    let draft: Bool
    let prerelease: Bool
    let publishedAt: Date?
    let assets: [ReleaseAsset]

    var version: AppVersion? { AppVersion(tagName) }
    var diskImage: ReleaseAsset? { asset(named: "HomeRoost.dmg") }
    var checksums: ReleaseAsset? { asset(named: "SHA256SUMS.txt") }

    private func asset(named name: String) -> ReleaseAsset? {
        assets.first { $0.name == name && $0.isOnGitHub }
    }

    static func decodeList(_ data: Data) throws -> [Release] {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([Release].self, from: data)
    }

    static func newest(in releases: [Release], after current: AppVersion,
                       includeTestBuilds: Bool, skipping skippedTag: String?) -> Release? {
        releases
            .filter { !$0.draft && $0.diskImage != nil && $0.tagName != skippedTag }
            .filter { includeTestBuilds || !($0.prerelease || $0.version?.prerelease.isEmpty == false) }
            .filter { $0.version.map { $0 > current } ?? false }
            .max { $0.version! < $1.version! }
    }
}

enum UpdateFrequency: String, CaseIterable, Identifiable {
    case everyLaunch, daily, weekly, never
    var id: String { rawValue }

    var label: String {
        switch self {
        case .everyLaunch: "Every time HomeRoost opens"
        case .daily:       "Every day"
        case .weekly:      "Every week"
        case .never:       "Never"
        }
    }

    func isDue(lastCheck: Date?, launchedAt: Date, now: Date) -> Bool {
        switch self {
        case .never:       false
        case .everyLaunch: lastCheck.map { $0 < launchedAt } ?? true
        case .daily:       elapsed(since: lastCheck, now: now) >= 86_400
        case .weekly:      elapsed(since: lastCheck, now: now) >= 7 * 86_400
        }
    }

    private func elapsed(since lastCheck: Date?, now: Date) -> TimeInterval {
        guard let lastCheck, lastCheck <= now else { return .infinity }
        return now.timeIntervalSince(lastCheck)
    }
}

enum UpdateError: LocalizedError, Equatable {
    case server(Int)
    case missingFiles
    case wrongSize
    case wrongChecksum
    case badDiskImage
    case badSignature
    case wrongApp
    case cannotReplaceApp

    var errorDescription: String? {
        switch self {
        case .server(403), .server(429): "GitHub is limiting requests from this network. Try again in an hour."
        case .server(let code): "GitHub answered with an error (\(code)). Try again later."
        case .missingFiles:     "This release has no checksums, so HomeRoost will not install it."
        case .wrongSize:        "The download is incomplete. Nothing was changed."
        case .wrongChecksum:    "The download does not match its checksum. Nothing was changed."
        case .badDiskImage:     "The download could not be opened. Nothing was changed."
        case .badSignature:     "The downloaded app is damaged. Nothing was changed."
        case .wrongApp:         "The download is not the expected HomeRoost version. Nothing was changed."
        case .cannotReplaceApp: "HomeRoost cannot replace itself here. Move it to Applications, or download the update from GitHub."
        }
    }
}

enum Checksum {
    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func listed(for name: String, in sums: String) -> String? {
        for line in sums.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            if fields.count == 2, fields[1].drop(while: { $0 == "*" }) == name { return fields[0].lowercased() }
        }
        return nil
    }

    static func verify(_ file: URL, asset: ReleaseAsset, sums: String) throws {
        let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int
        guard size == asset.size else { throw UpdateError.wrongSize }
        let actual = try sha256(of: file)
        guard listed(for: asset.name, in: sums) == actual else { throw UpdateError.wrongChecksum }
        if let digest = asset.digest, digest != "sha256:" + actual { throw UpdateError.wrongChecksum }
    }
}
