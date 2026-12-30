import AppKit
import SwiftUI

@MainActor
final class UpdateController: ObservableObject {
    enum Phase: Equatable {
        case idle, checking, upToDate, available, downloading, readyToRelaunch
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var release: Release?
    @Published private(set) var lastCheck: Date?
    @Published var isSheetPresented = false
    @Published var frequency: UpdateFrequency { didSet { defaults.set(frequency.rawValue, forKey: Key.frequency) } }
    @Published var installsAutomatically: Bool { didSet { defaults.set(installsAutomatically, forKey: Key.automatic) } }
    @Published var includesTestBuilds: Bool { didSet { defaults.set(includesTestBuilds, forKey: Key.testBuilds) } }

    let currentVersion: AppVersion?
    private enum Key {
        static let frequency = "updateFrequency"
        static let automatic = "updateInstallsAutomatically"
        static let testBuilds = "updateIncludesTestBuilds"
        static let skippedTag = "updateSkippedTag"
        static let lastCheck = "updateLastCheck"
    }
    private let defaults: UserDefaults
    private let app: URL
    private let bundleID: String
    private let launchedAt = Date()
    private let fetch: () async throws -> [Release]
    private let download: (Release) async throws -> URL
    private var staged: StagedApp?
    private var observers: [NSObjectProtocol] = []
    private var timer: Timer?

    init(defaults: UserDefaults = .standard,
         app: URL = Bundle.main.bundleURL,
         bundleID: String = Bundle.main.bundleIdentifier ?? "",
         version: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
         fetch: @escaping () async throws -> [Release] = GitHubReleases().fetch,
         download: @escaping (Release) async throws -> URL = GitHubReleases().downloadVerifiedDiskImage) {
        self.defaults = defaults
        self.app = app
        self.bundleID = bundleID
        self.fetch = fetch
        self.download = download
        currentVersion = version.flatMap(AppVersion.init)
        frequency = defaults.string(forKey: Key.frequency).flatMap(UpdateFrequency.init) ?? .daily
        installsAutomatically = defaults.bool(forKey: Key.automatic)
        includesTestBuilds = defaults.bool(forKey: Key.testBuilds)
        lastCheck = defaults.object(forKey: Key.lastCheck) as? Date
    }

    var canInstall: Bool { AppUpdateInstaller.canReplace(app) }
    var isWorking: Bool { phase == .checking || phase == .downloading }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.checkIfDue() }
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.installStagedApp() }
        })
        Task { await checkIfDue() }
    }

    func checkIfDue(now: Date = Date()) async {
        guard frequency.isDue(lastCheck: lastCheck, launchedAt: launchedAt, now: now) else { return }
        await check(userAsked: false)
    }

    func checkNow() async {
        await check(userAsked: true)
        isSheetPresented = phase == .available || phase == .readyToRelaunch
    }

    private func check(userAsked: Bool) async {
        guard !isWorking, staged == nil, let currentVersion else { return }
        let phaseBefore = phase
        phase = .checking
        do {
            let releases = try await fetch()
            lastCheck = Date()
            defaults.set(lastCheck, forKey: Key.lastCheck)
            release = Release.newest(in: releases, after: currentVersion, includeTestBuilds: includesTestBuilds,
                                     skipping: userAsked ? nil : defaults.string(forKey: Key.skippedTag))
            phase = release == nil ? .upToDate : .available
        } catch {
            phase = userAsked ? .failed(error.localizedDescription) : phaseBefore
            return
        }
        guard release != nil, !userAsked else { return }
        if installsAutomatically && canInstall { await downloadUpdate() }
        isSheetPresented = true
    }

    func downloadUpdate() async {
        guard phase != .downloading, staged == nil, let release, let version = release.version else { return }
        phase = .downloading
        do {
            guard canInstall else { throw UpdateError.cannotReplaceApp }
            let image = try await download(release)
            let (bundleID, app) = (bundleID, app)
            staged = try await Task.detached {
                defer { try? FileManager.default.removeItem(at: image) }
                return try AppUpdateInstaller.stage(diskImage: image, version: version, bundleID: bundleID, replacing: app)
            }.value
            phase = .readyToRelaunch
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    func relaunch() {
        guard installStagedApp() else { return }
        let reopen = Process()
        reopen.executableURL = URL(fileURLWithPath: "/bin/sh")
        reopen.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; open \"$2\"",
                            "sh", String(ProcessInfo.processInfo.processIdentifier), app.path]
        try? reopen.run()
        quitEvenWithSheetOpen()
    }

    private func quitEvenWithSheetOpen() {
        NSApp.windows.forEach { $0.preventsApplicationTerminationWhenModal = false }
        NSApp.terminate(nil)
    }

    @discardableResult
    func installStagedApp() -> Bool {
        guard let staged else { return false }
        do {
            try staged.replaceInstalledApp()
            self.staged = nil
            return true
        } catch {
            staged.discard()
            self.staged = nil
            phase = .failed(error.localizedDescription)
            return false
        }
    }

    func skipThisVersion() {
        defaults.set(release?.tagName, forKey: Key.skippedTag)
        release = nil
        phase = .idle
        isSheetPresented = false
    }

    func showPreview() {
        release = Release(
            tagName: "v9.9.9", name: "HomeRoost v9.9.9",
            body: "Sample release notes.\n\n### New\n- **Updates.** HomeRoost can now update itself.\n- A second line.\n\n### Fixes\n- Something small.",
            htmlUrl: GitHubReleases.page, draft: false, prerelease: false, publishedAt: Date(), assets: [])
        phase = .available
        isSheetPresented = true
    }
}
