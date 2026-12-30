import Foundation

struct GitHubReleases {
    static let page = URL(string: "https://github.com/phuanh004/homeroost/releases")!
    private static let list = URL(string: "https://api.github.com/repos/phuanh004/homeroost/releases?per_page=30")!
    private let session = URLSession(configuration: .ephemeral)

    func fetch() async throws -> [Release] {
        var request = URLRequest(url: Self.list, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("HomeRoost", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        try requireSuccess(response)
        return try Release.decodeList(data)
    }

    func downloadVerifiedDiskImage(of release: Release) async throws -> URL {
        guard let image = release.diskImage, let checksums = release.checksums else { throw UpdateError.missingFiles }
        let (sums, sumsResponse) = try await session.data(from: checksums.browserDownloadUrl)
        try requireSuccess(sumsResponse)
        let (file, imageResponse) = try await session.download(from: image.browserDownloadUrl)
        do {
            try requireSuccess(imageResponse)
            try Checksum.verify(file, asset: image, sums: String(decoding: sums, as: UTF8.self))
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
        return file
    }

    private func requireSuccess(_ response: URLResponse) throws {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw UpdateError.server(code) }
    }
}

struct StagedApp {
    let app: URL
    let target: URL

    func replaceInstalledApp() throws {
        _ = try FileManager.default.replaceItemAt(target, withItemAt: app)
        discard()
    }

    func discard() {
        try? FileManager.default.removeItem(at: app.deletingLastPathComponent())
    }
}

enum AppUpdateInstaller {
    static func canReplace(_ app: URL) -> Bool {
        let path = app.resolvingSymlinksInPath().path
        let files = FileManager.default
        return app.pathExtension == "app"
            && !path.contains("/AppTranslocation/")
            && files.isWritableFile(atPath: path)
            && files.isWritableFile(atPath: app.deletingLastPathComponent().path)
    }

    static func stage(diskImage: URL, version: AppVersion, bundleID: String, replacing target: URL) throws -> StagedApp {
        guard canReplace(target) else { throw UpdateError.cannotReplaceApp }
        let files = FileManager.default
        let mount = files.temporaryDirectory.appendingPathComponent("homeroost-update-\(UUID().uuidString)")
        try files.createDirectory(at: mount, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: mount) }
        guard run("/usr/bin/hdiutil", "attach", "-nobrowse", "-readonly", "-noautoopen",
                  "-mountpoint", mount.path, diskImage.path) else { throw UpdateError.badDiskImage }
        defer { _ = run("/usr/bin/hdiutil", "detach", "-force", mount.path) }

        let folder = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
        let staged = StagedApp(app: folder.appendingPathComponent("HomeRoost.app"), target: target)
        do {
            try files.copyItem(at: mount.appendingPathComponent("HomeRoost.app"), to: staged.app)
            try verify(staged.app, version: version, bundleID: bundleID)
        } catch {
            staged.discard()
            throw error
        }
        return staged
    }

    private static func verify(_ app: URL, version: AppVersion, bundleID: String) throws {
        guard run("/usr/bin/codesign", "--verify", "--deep", "--strict", app.path) else { throw UpdateError.badSignature }
        let plist = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        let found = (plist?["CFBundleShortVersionString"] as? String).flatMap(AppVersion.init)
        guard plist?["CFBundleIdentifier"] as? String == bundleID, found == version else {
            throw UpdateError.wrongApp
        }
    }

    private static func run(_ tool: String, _ arguments: String...) -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: tool)
        task.arguments = arguments
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return false }
        task.waitUntilExit()
        return task.terminationStatus == 0
    }
}
