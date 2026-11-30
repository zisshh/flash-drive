import AppKit
import FlashDriveCore
import SwiftUI

/// Snapshot mode: `FlashDrive --render-snapshots <folder>` renders every view with each of its fixture view models
/// to PNG files, in light and dark appearance at 2x scale, then exits. No window, no menu-bar item and no Dock
/// icon: the app's scenes are never started. This lets the UI be checked without a person clicking the menu bar.
/// File names read `<view>-<state>-<light|dark>.png`.
@MainActor
enum SnapshotRenderer {
    static let argument = "--render-snapshots"

    /// One view in one state. `usesAppKit` views hold AppKit-backed controls (text fields, switches, pickers),
    /// which ImageRenderer draws as placeholders, so they are captured from an offscreen hosting view instead.
    struct Snapshot {
        let name: String
        let view: AnyView
        var usesAppKit = false
    }

    /// Every view with each of its fixture view models.
    static var snapshots: [Snapshot] {
        let menus: [(String, MenuModel)] = [
            ("first-run-nothing-set-up", MenuFixtures.firstLaunch),
            ("no-fuse-runtime", MenuFixtures.noRuntime),
            ("one-remote-mounted-idle", MenuFixtures.mountedIdle),
            ("one-remote-uploading-with-queue", MenuFixtures.uploading),
            ("sign-in-expired", MenuFixtures.signInExpired),
            ("mount-failed-with-error-banner", MenuFixtures.mountFailedWithBanner),
            ("two-remotes-mixed-states", MenuFixtures.twoMixed),
            ("four-remotes-in-use", MenuFixtures.menu),
        ]
        let checklists: [(String, FirstRunChecklist)] = [
            ("first-run-nothing-set-up", MenuFixtures.firstLaunchChecklist),
            ("no-fuse-runtime-experimental-offer", MenuFixtures.checklist),
            ("extension-off", MenuFixtures.extensionOffChecklist),
            ("rclone-quarantined", MenuFixtures.quarantinedChecklist),
            ("all-done", MenuFixtures.doneChecklist),
        ]
        var result: [Snapshot] = []
        for (state, model) in menus {
            result.append(Snapshot(name: "menu-\(state)", view: AnyView(
                MenuContentView(model: model, send: { _ in }, footer: { _ in }, expandsUploads: true))))
        }
        for (state, checklist) in checklists {
            result.append(Snapshot(name: "checklist-\(state)", view: AnyView(
                ChecklistView(checklist: checklist, send: { _ in }))))
        }
        result.append(Snapshot(name: "rows-every-state", view: AnyView(
            VStack(alignment: .leading, spacing: 8) {
                ForEach(MenuFixtures.everyState.rows) { row in
                    RemoteRowView(row: row, send: { _ in })
                    Divider()
                }
            }
            .padding(12)
            .frame(width: 360))))
        let banners = menus.compactMap { state, model in model.banner.map { (state, $0) } }
        for (state, banner) in banners {
            result.append(Snapshot(name: "banner-\(state)", view: AnyView(
                BannerView(banner: banner, send: { _ in }).padding(12).frame(width: 360))))
        }
        result.append(Snapshot(name: "menubar-icons", view: AnyView(menuBarIcons)))
        return result + windowSnapshots
    }

    /// The S9 windows and sheets, each in every fixture state.
    private static var windowSnapshots: [Snapshot] {
        var result: [Snapshot] = []
        for (state, form, flow) in AddRemoteFixtures.states {
            result.append(Snapshot(name: "add-storage-\(state)", view: AnyView(
                AddRemoteView(form: .constant(form), state: flow)), usesAppKit: true))
        }
        for (state, settings, issues) in SettingsFixtures.states {
            result.append(Snapshot(name: "settings-\(state)", view: AnyView(
                SettingsView(settings: .constant(settings), issues: issues)), usesAppKit: true))
        }
        for (state, model) in QuitFixtures.states {
            result.append(Snapshot(name: "quit-\(state)", view: AnyView(QuitSheet(model: model)), usesAppKit: true))
        }
        for (state, model) in ActivityFixtures.states {
            result.append(Snapshot(name: "activity-\(state)", view: AnyView(
                ActivityView(remote: "work", model: model, send: { _ in })), usesAppKit: true))
        }
        result.append(Snapshot(name: "sign-in-again-waiting", view: AnyView(SignInAgainView(
            state: .signingIn(.waitingForBrowser, browserURL: AddRemoteFixtures.authURL), cancel: {})), usesAppKit: true))
        result.append(Snapshot(name: "sign-in-again-saving", view: AnyView(SignInAgainView(
            state: .signingIn(.saving), cancel: {})), usesAppKit: true))
        result.append(Snapshot(name: "nfs-consent", view: AnyView(NFSConsentSheet()), usesAppKit: true))
        for (state, question) in ClearCacheFixtures.states {
            result.append(Snapshot(name: "clear-cache-\(state)", view: AnyView(ClearCacheSheet(question: question)),
                                   usesAppKit: true))
        }
        return result
    }

    /// The menu-bar label for each icon state, side by side and captioned.
    private static var menuBarIcons: some View {
        let states: [(String, MenuModel)] = [
            ("Idle", MenuFixtures.idleIcon),
            ("Ready", MenuFixtures.mountedIdle),
            ("Busy", MenuFixtures.uploading),
            ("Attention", MenuFixtures.signInExpired),
        ]
        return HStack(spacing: 24) {
            ForEach(states, id: \.0) { caption, model in
                VStack(spacing: 6) {
                    MenuBarLabel(model: model)
                        .font(.system(size: 14))
                        .frame(height: 22)
                    Text(caption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
    }

    /// Renders every snapshot into `arguments[index of --render-snapshots + 1]`. Returns the process exit status.
    static func run(arguments: [String]) -> Int32 {
        guard let index = arguments.firstIndex(of: argument), arguments.indices.contains(index + 1) else {
            printError("usage: FlashDrive \(argument) <folder>")
            return 64
        }
        let folder = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            printError("can't create \(folder.path): \(error.localizedDescription)")
            return 73
        }
        NSApplication.shared.setActivationPolicy(.prohibited)
        var failures = 0
        for snapshot in snapshots {
            for (suffix, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
                let file = folder.appendingPathComponent("\(snapshot.name)-\(suffix).png")
                let written = snapshot.usesAppKit
                    ? renderHosted(snapshot.view, scheme: scheme, to: file)
                    : render(snapshot.view, scheme: scheme, to: file)
                if written {
                    FileHandle.standardOutput.write(Data((file.lastPathComponent + "\n").utf8))
                } else {
                    printError("failed to render \(file.lastPathComponent)")
                    failures += 1
                }
            }
        }
        return failures == 0 ? 0 : 1
    }

    /// Draws the view on the window background colour of the given appearance and writes a 2x PNG.
    private static func render(_ view: AnyView, scheme: ColorScheme, to file: URL) -> Bool {
        let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        var data: Data?
        (appearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance {
            let content = view
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: content)
            renderer.scale = 2
            guard let image = renderer.cgImage else { return }
            data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        }
        return write(data, to: file)
    }

    /// Lays the view out in a borderless window placed off every screen and never ordered in (nothing is shown),
    /// then caches its drawing, which includes AppKit-backed controls. 2x, like `render`.
    private static func renderHosted(_ view: AnyView, scheme: ColorScheme, to file: URL) -> Bool {
        let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView: view
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, scheme))
        host.appearance = appearance
        let size = host.fittingSize
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        defer { window.close() }
        guard size.width >= 1, size.height >= 1,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int((size.width * 2).rounded(.up)),
                                         pixelsHigh: Int((size.height * 2).rounded(.up)), bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return false }
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        return write(rep.representation(using: .png, properties: [:]), to: file)
    }

    private static func write(_ data: Data?, to file: URL) -> Bool {
        guard let data else { return false }
        do {
            try data.write(to: file, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    private static func printError(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}
