import SwiftUI

struct UpdateSheet: View {
    @ObservedObject var updates: UpdateController
    let isHubBusy: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                BrandLogoBadge(size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(updates.phase == .readyToRelaunch ? "Update ready" : "A new HomeRoost is available")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(HRTheme.ink)
                    Text(versionLine)
                        .font(.system(size: 12.5).monospacedDigit())
                        .foregroundStyle(HRTheme.heroSub)
                }
                Spacer(minLength: 0)
            }

            ScrollView {
                ReleaseNotes(markdown: updates.release?.body ?? "")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .frame(height: 220)
            .background(HRTheme.logBg)
            .clipShape(ChamferShape(cut: 8, cornerRadius: 4))
            .overlay(ChamferShape(cut: 8, cornerRadius: 4).stroke(HRTheme.line, lineWidth: HRTheme.borderWidth))

            Text("This updates the app only. If this Mac is your hub, it keeps running the installed version until you click Install Hub again.")
                .font(.system(size: 12))
                .foregroundStyle(HRTheme.mute)
                .fixedSize(horizontal: false, vertical: true)

            if case .failed(let message) = updates.phase {
                Text(message)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(HRTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                if let page = updates.release?.htmlUrl {
                    Link("View on GitHub", destination: page)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(HRTheme.link)
                }
                Spacer()
                if updates.phase != .readyToRelaunch {
                    Button("Skip This Version") { updates.skipThisVersion() }
                        .buttonStyle(ChamferButtonStyle(kind: .secondary))
                        .disabled(updates.isWorking)
                }
                Button("Later") { updates.isSheetPresented = false }
                    .buttonStyle(ChamferButtonStyle(kind: .secondary))
                primaryButton
            }
        }
        .padding(18)
        .frame(width: 560)
        .background(HRTheme.window)
    }

    private var versionLine: String {
        let from = updates.currentVersion?.description ?? "?"
        let to = updates.release?.version?.description ?? "?"
        let date = updates.release?.publishedAt?.formatted(date: .abbreviated, time: .omitted)
        return "\(from) → \(to)" + (date.map { " · \($0)" } ?? "")
    }

    @ViewBuilder private var primaryButton: some View {
        if updates.phase == .readyToRelaunch {
            Button("Restart HomeRoost") { updates.relaunch() }
                .buttonStyle(ChamferButtonStyle(kind: .primary))
                .disabled(isHubBusy)
                .keyboardShortcut(.defaultAction)
        } else if updates.canInstall {
            Button(updates.phase == .downloading ? "Downloading…" : "Install Update") {
                Task { await updates.downloadUpdate() }
            }
            .buttonStyle(ChamferButtonStyle(kind: .primary))
            .disabled(updates.isWorking)
            .keyboardShortcut(.defaultAction)
        } else if let image = updates.release?.diskImage {
            Link("Download", destination: image.browserDownloadUrl)
                .buttonStyle(ChamferButtonStyle(kind: .primary))
        }
    }
}

struct ReleaseNotes: View {
    let markdown: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                if line.hasPrefix("#") {
                    Text(inline(line.drop { $0 == "#" || $0 == " " }))
                        .font(.system(size: 13, weight: .bold))
                        .padding(.top, 4)
                } else if line.hasPrefix("- ") {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•")
                        Text(inline(line.dropFirst(2)))
                    }
                } else {
                    Text(inline(line.hasPrefix("> ") ? line.dropFirst(2) : line))
                }
            }
        }
        .font(.system(size: 12.5))
        .foregroundStyle(HRTheme.ink)
        .tint(HRTheme.link)
        .textSelection(.enabled)
    }

    private var lines: [Substring] {
        markdown.split(whereSeparator: \.isNewline).filter { !$0.allSatisfy(\.isWhitespace) }
    }

    private func inline(_ text: Substring) -> AttributedString {
        (try? AttributedString(markdown: String(text))) ?? AttributedString(String(text))
    }
}

struct UpdateSettingsView: View {
    @ObservedObject var updates: UpdateController

    var body: some View {
        Form {
            Section("Updates") {
                Picker("Check for updates", selection: $updates.frequency) {
                    ForEach(UpdateFrequency.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Download and install automatically", isOn: $updates.installsAutomatically)
                    .disabled(updates.frequency == .never)
                Toggle("Include test builds", isOn: $updates.includesTestBuilds)
            }
            Section {
                HStack {
                    Text(statusLine).foregroundStyle(.secondary)
                    Spacer()
                    Button("Check Now") { Task { await updates.checkNow() } }
                        .disabled(updates.isWorking)
                }
            } footer: {
                Text("Checks ask GitHub for the list of releases and send nothing about you or your home. Updates replace the app only, never the installed hub.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var statusLine: String {
        switch updates.phase {
        case .checking:            "Checking…"
        case .downloading:         "Downloading…"
        case .readyToRelaunch:     "Restart HomeRoost to finish updating."
        case .available:           "Version \(updates.release?.version?.description ?? "?") is available."
        case .failed(let message): message
        case .upToDate:            "HomeRoost is up to date."
        case .idle: updates.lastCheck.map { "Last checked \($0.formatted(date: .abbreviated, time: .shortened))." } ?? "Not checked yet."
        }
    }
}

struct UpdateFooterButton: View {
    @ObservedObject var updates: UpdateController

    var body: some View {
        if updates.phase == .available || updates.phase == .readyToRelaunch {
            Button(updates.phase == .available ? "Update available" : "Restart to update") {
                updates.isSheetPresented = true
            }
            .buttonStyle(.plain)
            .foregroundStyle(HRTheme.accent)
        } else {
            SettingsLink { Text("Updates") }
                .buttonStyle(.plain)
                .foregroundStyle(HRTheme.link)
        }
    }
}
