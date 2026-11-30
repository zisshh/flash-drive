import FlashDriveCore
import SwiftUI

/// What the Settings window can ask its owner to do. The owner keeps the edited copy, re-runs
/// `FlashDriveSettings.validated(paths:fs:)` after each change (off the main actor: it writes a probe file) and saves.
struct SettingsActions: Sendable {
    /// Folder picker for `mountRoot`.
    var chooseMountRoot: @MainActor @Sendable () -> Void = {}
    /// The "Use without installing anything" switch. `true` must show `NFSConsentSheet` first and set
    /// `allowNFSFallback` only on confirm; `false` sets it at once.
    var setNFSFallback: @MainActor @Sendable (Bool) -> Void = { _ in }
    /// File picker for `rclonePathOverride`.
    var chooseRclone: @MainActor @Sendable () -> Void = {}
    /// Clears `rclonePathOverride`.
    var useAutomaticRclone: @MainActor @Sendable () -> Void = {}
    var revealLogs: @MainActor @Sendable () -> Void = {}
    var save: @MainActor @Sendable () -> Void = {}
    var cancel: @MainActor @Sendable () -> Void = {}
}

/// The Settings window (01-architecture.md §6.3): mount folder; the cache's size, age and free space (R4), with
/// read-ahead; runtime, the two fallback switches, modified dates, the rclone path and the logs. Edits a
/// `FlashDriveSettings` binding and shows the wording of the issues it is given plus the cache age check from
/// `SettingsPresenter.messages(_:settings:)`. *Save* is off while there is any problem.
struct SettingsView: View {
    static let windowID = "settings"

    @Binding var settings: FlashDriveSettings
    let issues: [SettingsIssue]
    var actions = SettingsActions()

    /// The issues' wording plus the cache age check (`SettingsPresenter.messages(_:settings:)`).
    private var problems: [String] { SettingsPresenter.messages(issues, settings: settings) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WindowTitle(text: SettingsPresenter.title)
                .padding([.horizontal, .top], 20)
            Form {
                Section {
                    LabeledContent(SettingsPresenter.mountRootLabel) {
                        pathAndButton(SettingsPresenter.displayPath(settings.mountRoot),
                                      button: SettingsPresenter.chooseLabel, action: actions.chooseMountRoot)
                    }
                }
                Section {
                    sizePicker(SettingsPresenter.cacheSizeLabel, $settings.cacheMaxSize,
                               SettingsPresenter.cacheSizeChoices(current: settings.cacheMaxSize))
                    Picker(SettingsPresenter.cacheMaxAgeLabel, selection: $settings.cacheMaxAge) {
                        ForEach(SettingsPresenter.cacheMaxAgeChoices(current: settings.cacheMaxAge), id: \.self) { age in
                            Text(SettingsPresenter.ageLabel(age)).tag(age)
                        }
                    }
                    sizePicker(SettingsPresenter.minFreeSpaceLabel, $settings.cacheMinFreeSpace,
                               SettingsPresenter.minFreeSpaceChoices(current: settings.cacheMinFreeSpace))
                    sizePicker(SettingsPresenter.readAheadLabel, $settings.readAhead,
                               SettingsPresenter.readAheadChoices(current: settings.readAhead))
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(SettingsPresenter.cacheHelpLines(settings), id: \.self) { line in
                            Text(line)
                        }
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                Section {
                    Picker(SettingsPresenter.runtimeLabel, selection: $settings.preferredRuntime) {
                        ForEach(SettingsPresenter.runtimeChoices, id: \.self) { kind in
                            Text(SettingsPresenter.runtimeLabel(kind)).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)
                    Toggle(isOn: $settings.useFuseTNFSBackend) {
                        Text(SettingsPresenter.fuseTNFSLabel)
                        Text(SettingsPresenter.fuseTNFSHelp)
                    }
                    Toggle(isOn: Binding(get: { settings.allowNFSFallback }, set: { actions.setNFSFallback($0) })) {
                        Text(SettingsPresenter.nfsFallbackLabel)
                        Text(SettingsPresenter.nfsFallbackHelp)
                    }
                    Toggle(SettingsPresenter.noMtimeLabel, isOn: $settings.useNoMtime)
                }
                Section {
                    LabeledContent(SettingsPresenter.rcloneLabel) {
                        HStack(spacing: 8) {
                            pathAndButton(SettingsPresenter.rclonePathText(settings.rclonePathOverride),
                                          button: SettingsPresenter.chooseLabel, action: actions.chooseRclone)
                            if settings.rclonePathOverride != nil {
                                Button(SettingsPresenter.useAutomaticRcloneLabel, action: actions.useAutomaticRclone)
                            }
                        }
                    }
                    LabeledContent(SettingsPresenter.logsLabel) {
                        Button(SettingsPresenter.revealLogsLabel, action: actions.revealLogs)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            VStack(alignment: .leading, spacing: 10) {
                if !problems.isEmpty {
                    IssueList(issues: problems)
                }
                HStack {
                    Text(SettingsPresenter.applyNote)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(SettingsPresenter.cancelLabel, action: actions.cancel)
                        .keyboardShortcut(.cancelAction)
                    Button(SettingsPresenter.saveLabel, action: actions.save)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!problems.isEmpty)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
        }
        .frame(width: 560)
    }

    private func pathAndButton(_ path: String, button: String, action: @escaping @MainActor @Sendable () -> Void) -> some View {
        HStack(spacing: 8) {
            Text(path)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Button(button, action: action)
        }
    }

    private func sizePicker(_ title: String, _ value: Binding<ByteCount>, _ choices: [ByteCount]) -> some View {
        Picker(title, selection: value) {
            ForEach(choices, id: \.self) { size in
                Text(SettingsPresenter.sizeLabel(size)).tag(size)
            }
        }
    }
}

/// Fixture states for previews and snapshots.
enum SettingsFixtures {
    static let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)

    /// A customised file: 3 GB cache and 45 minutes (neither a preset), macFUSE preferred, both fallbacks on, a
    /// chosen rclone.
    static let customised = FlashDriveSettings(
        mountRoot: home.appending(path: "Cloud", directoryHint: .isDirectory),
        cacheMaxSize: .gib(3), cacheMinFreeSpace: .gib(10), cacheMaxAge: .minutes(45), readAhead: ByteCount(bytes: 0),
        preferredRuntime: .macFUSE, allowNFSFallback: true, useFuseTNFSBackend: true, useNoMtime: true,
        rclonePathOverride: home.appending(path: "bin/rclone"))

    /// The defaults with "Use without installing anything" on, so the cache help shows the built-in mode's wording.
    static let builtInMode: FlashDriveSettings = {
        var settings = FlashDriveSettings()
        settings.allowNFSFallback = true
        return settings
    }()

    /// A cache below 1 GB kept only 30 seconds, and a mount folder inside the cache that can't be written.
    static let invalid = FlashDriveSettings(
        mountRoot: home.appending(path: "Library/Application Support/com.example.flashdrive/vfs-cache/mnt",
                                  directoryHint: .isDirectory),
        cacheMaxSize: .mib(512), cacheMaxAge: .seconds(30))

    /// (state name, settings, issues)
    static let states: [(String, FlashDriveSettings, [SettingsIssue])] = [
        ("defaults", FlashDriveSettings(), []),
        ("customised", customised, []),
        ("built-in-mode", builtInMode, []),
        ("with-issues", invalid, [.cacheTooSmall, .mountRootInsideCache, .mountRootNotWritable]),
    ]
}

#if !NO_PREVIEW_MACROS  // the Command Line Tools have no Previews macro plugin (scripts/build-clt.sh)
#Preview("Settings: defaults") {
    SettingsView(settings: .constant(FlashDriveSettings()), issues: [])
}

#Preview("Settings: issues") {
    SettingsView(settings: .constant(SettingsFixtures.invalid), issues: [.cacheTooSmall, .mountRootNotWritable])
}
#endif
