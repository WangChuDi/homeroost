import Foundation

@MainActor var failures = 0

@MainActor func check(_ label: String, _ passed: Bool) {
    print("\(passed ? "PASS" : "FAIL"): \(label)")
    if !passed { failures += 1 }
}

@MainActor func throwsError(_ expected: UpdateError, _ body: () throws -> Void) -> Bool {
    do { try body(); return false } catch { return error as? UpdateError == expected }
}

@main
struct UpdateTests {
    @MainActor static func main() async throws {
        let releases = try Release.decodeList(Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
        versions()
        selection(releases)
        frequency()
        try checksums(releases[0])
        await controller(releases)
        if CommandLine.arguments.count > 2 {
            try await liveUpdate(of: URL(fileURLWithPath: CommandLine.arguments[2]))
        }
        print(failures == 0 ? "All update tests passed." : "\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }

    @MainActor static func versions() {
        let ordered = ["0.1.1-test.7", "0.1.1-test.10", "0.1.1", "0.1.2", "0.1.10", "v0.2", "1.0.0-beta", "1.0.0"]
        for (low, high) in zip(ordered, ordered.dropFirst()) {
            check("\(low) < \(high)", AppVersion(low)! < AppVersion(high)! && !(AppVersion(high)! < AppVersion(low)!))
        }
        check("v prefix and missing patch are ignored", AppVersion("v0.2") == AppVersion("0.2.0"))
        for junk in ["", "v", "latest", "1..2", "1.x"] { check("reject '\(junk)'", AppVersion(junk) == nil) }
    }

    @MainActor static func selection(_ releases: [Release]) {
        func newest(_ current: String, tests: Bool = false, skip: String? = nil, from list: [Release]? = nil) -> String? {
            Release.newest(in: list ?? releases, after: AppVersion(current)!, includeTestBuilds: tests, skipping: skip)?.tagName
        }
        check("0.1.0 is offered 0.1.2", newest("0.1.0") == "v0.1.2")
        check("0.1.2 is up to date", newest("0.1.2") == nil)
        check("newer local build is not downgraded", newest("0.2.0") == nil)
        check("skipped version is not offered", newest("0.1.1", skip: "v0.1.2") == nil)
        check("test build is offered its final release", newest("0.1.2-test.9") == "v0.1.2")
        let onlyTest = releases.filter(\.prerelease)
        check("test build hidden by default", newest("0.1.0", from: onlyTest) == nil)
        check("test build offered when included", newest("0.1.0", tests: true, from: onlyTest) == "v0.1.1-test.7")
    }

    @MainActor static func frequency() {
        let now = Date(), launch = now.addingTimeInterval(-60)
        func due(_ f: UpdateFrequency, hoursAgo: Double?) -> Bool {
            f.isDue(lastCheck: hoursAgo.map { now.addingTimeInterval(-$0 * 3600) }, launchedAt: launch, now: now)
        }
        check("never is never due", !due(.never, hoursAgo: nil) && !due(.never, hoursAgo: 9999))
        check("first check is due", due(.everyLaunch, hoursAgo: nil) && due(.daily, hoursAgo: nil) && due(.weekly, hoursAgo: nil))
        check("every launch checks once per launch", due(.everyLaunch, hoursAgo: 1) && !due(.everyLaunch, hoursAgo: 0))
        check("daily waits a day", !due(.daily, hoursAgo: 23) && due(.daily, hoursAgo: 25))
        check("weekly waits a week", !due(.weekly, hoursAgo: 167) && due(.weekly, hoursAgo: 169))
        check("clock set back still checks", due(.daily, hoursAgo: -48))
    }

    @MainActor static func checksums(_ release: Release) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("abc".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let abc = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        func asset(size: Int = 3, digest: String? = "sha256:" + abc) -> ReleaseAsset {
            ReleaseAsset(name: "HomeRoost.dmg", size: size, digest: digest, browserDownloadUrl: release.htmlUrl)
        }
        let sums = "\(abc)  HomeRoost.dmg\n"
        check("matching file accepted", (try? Checksum.verify(file, asset: asset(), sums: sums)) != nil)
        check("wrong size refused", throwsError(.wrongSize) { try Checksum.verify(file, asset: asset(size: 4), sums: sums) })
        check("wrong listed checksum refused", throwsError(.wrongChecksum) {
            try Checksum.verify(file, asset: asset(), sums: String(repeating: "0", count: 64) + "  HomeRoost.dmg")
        })
        check("missing checksum refused", throwsError(.wrongChecksum) { try Checksum.verify(file, asset: asset(), sums: "\(abc)  other.dmg") })
        check("wrong GitHub digest refused", throwsError(.wrongChecksum) { try Checksum.verify(file, asset: asset(digest: "sha256:00"), sums: sums) })
    }

    @MainActor static func controller(_ releases: [Release]) async {
        let suite = "homeroost-update-tests"
        func make(_ version: String = "0.1.1", _ fetch: @escaping () async throws -> [Release]) -> UpdateController {
            UpdateController(defaults: UserDefaults(suiteName: suite)!, app: URL(fileURLWithPath: "/nonexistent/HomeRoost.app"),
                             bundleID: "test", version: version, fetch: fetch, download: { _ in throw UpdateError.missingFiles })
        }
        func reset() { UserDefaults.standard.removePersistentDomain(forName: suite) }

        reset()
        var requests = 0
        let off = make { requests += 1; return releases }
        off.frequency = .never
        await off.checkIfDue()
        await off.checkIfDue(now: .distantFuture)
        check("off sends zero requests", requests == 0)
        await make { requests += 1; return releases }.checkIfDue()
        check("off is remembered after a restart", requests == 0)
        await off.checkNow()
        check("Check Now works while off", requests == 1 && off.phase == .available && off.isSheetPresented)

        reset()
        let daily = make { requests += 1; return releases }
        requests = 0
        await daily.checkIfDue()
        await daily.checkIfDue()
        check("daily sends one request, then waits", requests == 1)
        daily.skipThisVersion()
        await daily.checkIfDue(now: Date().addingTimeInterval(90_000))
        check("skipped version stays quiet", requests == 2 && daily.phase == .upToDate && !daily.isSheetPresented)
        await daily.checkNow()
        check("Check Now shows a skipped version", daily.phase == .available)

        reset()
        let offline = make { throw URLError(.notConnectedToInternet) }
        await offline.checkIfDue()
        check("background failure is quiet and retried", offline.phase == .idle && offline.lastCheck == nil && !offline.isSheetPresented)
        await offline.checkNow()
        if case .failed = offline.phase { check("Check Now reports a failure", true) } else { check("Check Now reports a failure", false) }
        reset()
    }

    @MainActor static func liveUpdate(of app: URL) async throws {
        let info = { NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))! }
        let before = info()["CFBundleShortVersionString"] as! String
        let bundleID = info()["CFBundleIdentifier"] as! String
        let suite = "homeroost-update-live-test"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let updates = UpdateController(defaults: UserDefaults(suiteName: suite)!, app: app, bundleID: bundleID, version: before)
        await updates.checkNow()
        check("live: \(before) finds \(updates.release?.tagName ?? "nothing")", updates.phase == .available)
        await updates.downloadUpdate()
        check("live: downloaded, verified and staged (\(updates.phase))", updates.phase == .readyToRelaunch)
        check("live: app untouched until restart", info()["CFBundleShortVersionString"] as! String == before)
        check("live: replaced", updates.installStagedApp())
        check("live: now \(info()["CFBundleShortVersionString"]!)", AppVersion(info()["CFBundleShortVersionString"] as! String) == updates.release?.version)

        let image = try await GitHubReleases().downloadVerifiedDiskImage(of: updates.release!)
        defer { try? FileManager.default.removeItem(at: image) }
        check("live: other app id refused", throwsError(.wrongApp) {
            _ = try AppUpdateInstaller.stage(diskImage: image, version: updates.release!.version!, bundleID: "other", replacing: app)
        })
        check("live: app without its test suffix refused", throwsError(.wrongApp) {
            let testBuild = AppVersion(updates.release!.version!.description + "-test.1")!
            _ = try AppUpdateInstaller.stage(diskImage: image, version: testBuild, bundleID: bundleID, replacing: app)
        })
        check("live: other version refused", throwsError(.wrongApp) {
            _ = try AppUpdateInstaller.stage(diskImage: image, version: AppVersion("9.9.9")!, bundleID: bundleID, replacing: app)
        })
    }
}
