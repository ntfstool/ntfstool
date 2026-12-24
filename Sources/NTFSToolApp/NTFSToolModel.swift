// Copyright © 2019-2026 NTFSTool.
// SPDX-License-Identifier: MIT
// NTFSToolModel.swift
//
// Part of NTFSToolApp. The view model: every user-visible flow lives here.
//
// The views (SwiftUI) and the AppKit shell only read the model's published
// state and call its methods. The model in turn touches the outside world only
// through injected protocols:
//
//   NTFSToolDiskSystem             - list / mount / unmount / eject disks
//   NTFSToolDriverStatusProviding  - is the file system extension enabled?
//   Presenting                     - alerts, opening URLs, revealing in Finder
//   Notifying                      - system notifications
//   FlowExecutor                   - which thread flows run on
//
// That is what lets the unit tests and demo mode drive the full UI logic with
// in-memory disks and scripted alerts.

import AppKit
import Combine
import Foundation
import NTFSToolCore

/// State and actions behind the main window.
public final class NTFSToolModel: ObservableObject {
    /// Project website.
    public static let websiteURL = URL(string: "https://ntfstool.com")!
    /// Online help.
    public static let helpURL = URL(string: "https://ntfstool.com/help.html")!
    /// Source code.
    public static let githubURL = URL(string: "https://github.com/ntfstool/ntfstool")!
    /// Information page about NTFSTool Pro, the separate edition that can also
    /// handle cases this free app cannot (see `showsProLink`).
    public static let softwareUpdateURL = URL(string: "x-apple.systempreferences:com.apple.Software-Update-Settings.extension")!
    public static let proURL = URL(string: "https://ntfstool.com/?utm_source=github_opensource")!
    /// System Settings > General > Login Items & Extensions; used when the
    /// system cannot open the File System Extensions list directly.
    public static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!
    /// While the guide waits for the user, the extension status is checked every
    /// `guidePollInterval` seconds, at most `guidePollLimit` times (10 minutes).
    public static let guidePollInterval: TimeInterval = 2
    public static let guidePollLimit = 300

    /// NTFS volumes, sorted by name.
    @Published public private(set) var volumes: [NTFSToolVolume] = []
    /// The volume selected in the sidebar (nil = first one).
    @Published public var selectedID: String?
    /// Extension status from the last refresh.
    @Published public private(set) var driver: NTFSToolDriverStatus = .unknown
    /// Volumes with an operation in progress (shows a progress overlay).
    @Published public private(set) var busy: [String: BusyKind] = [:]
    /// False until the first refresh finished (shows a spinner instead of "no drives").
    @Published public private(set) var loaded = false
    /// True after "Open System Settings" was clicked, while waiting for the switch.
    @Published public private(set) var guideWaiting = false
    /// True if System Settings opened directly at the extension list (changes the step text).
    @Published public private(set) var guideDirect = false

    let system: NTFSToolDiskSystem
    let driverStatus: NTFSToolDriverStatusProviding
    let presenter: Presenting
    let exec: FlowExecutor
    let notifier: Notifying
    /// Number of status checks made by the current guide session.
    var pollCount = 0

    /// Called (on the main thread) when a new drive appears after launch.
    public var onInsertion: (InsertionCard) -> Void = { _ in }
    /// Brings the main window to the front (set by the app delegate).
    public var showWindow: () -> Void = {}
    /// Volume ids seen in the previous refresh; nil before the first one, so
    /// drives that were already connected at launch do not trigger notifications.
    var insertionSeen: Set<String>?

    public init(system: NTFSToolDiskSystem, driver: NTFSToolDriverStatusProviding, presenter: Presenting, exec: FlowExecutor = .live,
                notifier: Notifying = NoNotifier()) {
        self.system = system
        driverStatus = driver
        self.presenter = presenter
        self.exec = exec
        self.notifier = notifier
    }

    /// The selected volume, falling back to the first one.
    public var selected: NTFSToolVolume? { volumes.first { $0.id == selectedID } ?? volumes.first }
    /// Show the "turn on the extension" card: it is known to be off, or the guide is running.
    public var showsGuide: Bool { driver == .needsEnable || guideWaiting }
    /// When the status cannot be queried, a volume mounted by
    /// Apple's read-only driver is the best hint that the extension is off,
    /// so a short version of the card is shown.
    public var suggestsGuide: Bool { driver == .unknown && volumes.contains { $0.state == .readOnlySystem } }

    /// Whether to show the quiet "Learn about NTFSTool Pro" link for a volume.
    /// Only where this app genuinely cannot help: Windows left the drive in a
    /// state that this app does not repair, or macOS 15 cannot write with FSKit.
    /// A lock switch needs no other app.
    public func showsProLink(for v: NTFSToolVolume) -> Bool {
        v.state == .readOnly(.notSafelyClosed) || v.state == .readOnly(.needsCheck) || (v.state == .readOnlySystem && !canWrite)
    }

    /// False on macOS 15, where the system only mounts NTFS drives read-only (see `NTFSToolDriverStatus.unsupportedOS`).
    public var canWrite: Bool { driver != .unsupportedOS }

    func ui(_ block: @escaping () -> Void) { exec.publish(block) }

    // MARK: Refresh

    /// Reloads volumes and the extension status (asynchronously in the app).
    public func refresh() { exec.run { self.refreshNow() } }

    /// Reloads synchronously on the current (flow) thread and publishes the result.
    @discardableResult
    func refreshNow() -> [NTFSToolVolume] {
        let vols = system.volumes()
        let drv = driverStatus.status()
        noteInsertions(vols, drv)
        ui {
            self.volumes = vols
            self.driver = drv
            self.loaded = true
            // Keep the selection valid when the selected drive goes away.
            if let id = self.selectedID, !vols.contains(where: { $0.id == id }) { self.selectedID = vols.first?.id }
            if self.selectedID == nil { self.selectedID = vols.first?.id }
        }
        return vols
    }

    /// Emits an insertion card for every volume that was not there last time.
    func noteInsertions(_ vols: [NTFSToolVolume], _ drv: NTFSToolDriverStatus) {
        if let seen = insertionSeen {
            for v in vols where !seen.contains(v.id) {
                let kind: InsertionCard.Kind
                switch v.state {
                case .writable: kind = .mounted(readOnly: nil)
                case .readOnly(let reason): kind = .mounted(readOnly: reason)
                case .readOnlySystem, .unmounted: kind = drv == .unsupportedOS ? .unsupportedOS : .needsAction
                }
                let card = InsertionCard(volumeID: v.id, name: v.volume.displayName, kind: kind)
                ui { self.onInsertion(card) }
            }
        }
        insertionSeen = Set(vols.map(\.id))
    }

    func setBusy(_ id: String, _ kind: BusyKind?) { ui { self.busy[id] = kind } }

    func alert(_ title: String, _ message: String, style: AlertStyle = .warning) {
        _ = presenter.alert(title: L(title), message: L(message), buttons: [L("done")], style: style)
    }

    /// Explains why a volume is read-only and how to fix it.
    func explain(_ reason: NTFSToolReadOnlyReason) {
        alert("ro_\(reason.rawValue)_title", "ro_\(reason.rawValue)_body", style: .info)
    }

    // MARK: Volume actions

    /// Shows a mounted volume in Finder.
    public func open(_ v: NTFSToolVolume) {
        guard v.volume.isMounted else { return }
        presenter.reveal(v.volume.mountPoint)
    }

    /// Tries to get a volume mounted read-write by our module.
    public func makeWritable(_ v: NTFSToolVolume) { exec.run { self.makeWritableFlow(v) } }

    /// Mounting an unmounted volume is the same flow.
    public func mount(_ v: NTFSToolVolume) { makeWritable(v) }

    /// The make-writable flow:
    ///
    /// 1. Volumes our module had to mount read-only cannot be fixed here: explain why and stop.
    /// 2. macOS 15: cannot be made writable; only mount it if it is not mounted.
    /// 3. Extension off: start the guide instead (unless `quiet`).
    /// 4. If Apple's read-only driver has it mounted, unmount it first.
    /// 5. Ask DiskArbitration to mount it again; with the extension on, the
    ///    system picks our module and the volume becomes writable.
    /// 6. The sandbox may refuse step 5 for physical drives. Then the only way
    ///    is to eject the drive and reconnect it, so the user is asked to do that.
    func makeWritableFlow(_ v: NTFSToolVolume, quiet: Bool = false) {
        switch v.state {
        case .writable: return
        case .readOnly(let reason):
            explain(reason)
            return
        case .readOnlySystem, .unmounted:
            break
        }
        let status = driverStatus.status()
        if status == .unsupportedOS {
            if v.state == .unmounted { mountReadOnlyFlow(v) }
            return
        }
        if status == .needsEnable {
            refreshNow()
            if !quiet { startGuide() }
            return
        }
        setBusy(v.id, .mounting)
        defer { setBusy(v.id, nil) }
        if v.state == .readOnlySystem {
            switch system.unmount(v.id) {
            case .ok: break
            case .busy:
                alert("busy_title", "busy_body")
                return
            default:
                reconnectFlow(v, unmountedAlready: false)
                return
            }
        }
        let r = system.mount(v.id)
        let after = refreshNow().first { $0.id == v.id }
        if r == .ok, after?.state == .writable {
            notifier.notify(id: "mounted-\(v.id)", title: L("notify_writable_title"), body: L("notify_writable_body", ["name": v.volume.displayName]))
            return
        }
        if r == .ok, case .readOnly(let reason)? = after?.state {
            explain(reason)
            return
        }
        reconnectFlow(v, unmountedAlready: true)
    }

    /// macOS 15: mount with Apple's read-only driver. If the sandbox refuses, the drive has to be reconnected.
    func mountReadOnlyFlow(_ v: NTFSToolVolume) {
        setBusy(v.id, .mounting)
        defer { setBusy(v.id, nil) }
        let r = system.mount(v.id)
        refreshNow()
        guard r != .ok else { return }
        // No message: `reconnect_body` promises a writable mount.
        if presenter.alert(title: L("reconnect_title"), message: "", buttons: [L("eject"), L("cancel")], style: .info) == 0 { ejectFlow(v) }
    }

    /// The app could not remount the drive itself: offer to eject it safely so
    /// the user can reconnect it (the system then mounts it with our module).
    /// If the user declines, try to mount it back so it does not stay unmounted.
    func reconnectFlow(_ v: NTFSToolVolume, unmountedAlready: Bool) {
        let r = presenter.alert(title: L("reconnect_title"), message: L("reconnect_body", ["name": v.volume.displayName]),
                                buttons: [L("eject"), L("cancel")], style: .info)
        guard r == 0 else {
            if unmountedAlready { _ = system.mount(v.id); refreshNow() }
            return
        }
        ejectFlow(v)
    }

    /// Ejects the whole disk that holds the volume.
    public func eject(_ v: NTFSToolVolume) { exec.run { self.ejectFlow(v) } }

    func ejectFlow(_ v: NTFSToolVolume) {
        setBusy(v.id, .unmounting)
        defer { setBusy(v.id, nil) }
        let r = system.eject(v.volume.wholeDisk)
        refreshNow()
        switch r {
        case .ok:
            notifier.notify(id: "ejected-\(v.id)", title: L("notify_ejected_title"), body: L("notify_ejected_body", ["name": v.volume.displayName]))
        case .busy:
            alert("busy_title", "busy_body")
        case .notPrivileged, .failed:
            alert("eject_failed_title", "eject_failed_body")
        }
    }

    // MARK: Settings

    /// Shared settings file read by the FSKit module (App Group); nil when the build has no App Group,
    /// in which case the settings are hidden and the module uses its defaults.
    public var settingsURL: URL? { didSet { caseInsensitive = SharedSettings.load(settingsURL).caseInsensitive } }
    /// Names ignore case, like Windows. Off by default; applies to drives mounted after the change.
    @Published public private(set) var caseInsensitive = false

    /// Menu action. Turning it on first explains the risk: on a drive that already holds names
    /// differing only in case, those names resolve to one file, so the wrong one may be opened or deleted.
    public func toggleCaseInsensitive() {
        guard let url = settingsURL else { return }
        let on = !caseInsensitive
        if on {
            let r = presenter.alert(title: L("nocase_confirm_title"), message: L("nocase_confirm_body"),
                                    buttons: [L("nocase_turn_on"), L("cancel")], style: .warning)
            guard r == 0 else { return }
        }
        do { try SharedSettings(caseInsensitive: on).save(url) } catch {
            alert("settings_failed_title", "settings_failed_body")
            return
        }
        caseInsensitive = on
        // The module reads the setting when it mounts a drive; drives mounted now keep the old behavior.
        if volumes.contains(where: { $0.volume.isMounted && $0.state != .readOnlySystem }) {
            alert("nocase_reconnect_title", "nocase_reconnect_body", style: .info)
        }
    }

    // MARK: Extension guide

    /// Opens the extension settings and starts polling until the switch is on.
    public func startGuide() {
        let direct = driverStatus.openSettings()
        if !direct { presenter.open(NTFSToolModel.settingsURL) }
        pollCount = 0
        ui {
            self.guideDirect = direct
            self.guideWaiting = true
        }
        pollGuide()
    }

    /// Stops waiting (the card stays visible while the extension is still off).
    public func cancelGuide() {
        ui { self.guideWaiting = false }
    }

    /// One polling step: stop if cancelled, finish if enabled, give up after the limit.
    func pollGuide() {
        exec.after(NTFSToolModel.guidePollInterval) { [weak self] in
            guard let self = self else { return }
            var waiting = true
            AlertPresenter.onMainSync { waiting = self.guideWaiting }
            guard waiting else { return }
            self.pollCount += 1
            if self.driverStatus.status() == .ready {
                self.guideDone()
            } else if self.pollCount < NTFSToolModel.guidePollLimit {
                self.pollGuide()
            } else {
                self.ui { self.guideWaiting = false }
            }
        }
    }

    /// The extension was just enabled: drives that Apple's driver mounted
    /// read-only before are remounted so they become writable too.
    func guideDone() {
        ui { self.guideWaiting = false }
        let vols = refreshNow()
        notifier.notify(id: "driver-ready", title: L("notify_driver_ready_title"), body: L("notify_driver_ready_body"))
        for v in vols where v.state == .readOnlySystem { makeWritableFlow(v, quiet: true) }
    }

    // MARK: Links (opened in the browser only when the user clicks)

    public func openWebsite() { presenter.open(NTFSToolModel.websiteURL) }
    public func openHelp() { presenter.open(NTFSToolModel.helpURL) }
    public func openGitHub() { presenter.open(NTFSToolModel.githubURL) }
    /// System Settings › General › Software Update.
    public func openSoftwareUpdate() { presenter.open(NTFSToolModel.softwareUpdateURL) }
    public func openProInfo() { presenter.open(NTFSToolModel.proURL) }

    /// Handles a click on an insertion notification or one of its buttons.
    public func performInsertion(volumeID: String, action: InsertionAction) {
        guard let v = volumes.first(where: { $0.id == volumeID }) else { return }
        switch action {
        case .show:
            showWindow()
            selectedID = volumeID
        case .open: open(v)
        case .eject: eject(v)
        case .mount: makeWritable(v)
        }
    }

    // MARK: System events

    /// A disk appeared, disappeared, was mounted or unmounted.
    public func diskChanged() { refresh() }
    /// The user came back to the app (maybe from System Settings).
    public func appDidBecomeActive() { refresh() }
}

extension AlertPresenter {
    /// Reads model state synchronously on the main thread (where @Published
    /// properties are written). In tests the caller is already on the main thread.
    static func onMainSync(_ block: () -> Void) {
        if Thread.isMainThread { block() } else { DispatchQueue.main.sync(execute: block) }
    }
}

/// The real extension status, queried through FSKit.
public final class LiveDriverStatus: NTFSToolDriverStatusProviding {
    /// Bundle id of our FSKit module. The build script names the extension
    /// `<app bundle id>.fskit`, so it is derived from the running app.
    public static let bundleID = (Bundle.main.bundleIdentifier ?? "") + ".fskit"
    public init() {}

    public func status() -> NTFSToolDriverStatus {
        guard #available(macOS 26, *) else { return .unsupportedOS }
        guard let on = FSKitSystem.isEnabled(bundleID: LiveDriverStatus.bundleID) else { return .unknown }
        return on ? .ready : .needsEnable
    }

    public func openSettings() -> Bool { FSKitSystem.openExtensionsSettings() }
}
