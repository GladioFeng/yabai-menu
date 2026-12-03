// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import CoreGraphics
import ApplicationServices
import notify

enum YabaiAction: Equatable {
    case focus(spaceID: Int?, window: Int?)
    case toggleFloat(window: Int, pid: Int32)
    case rename(spaceID: Int, label: String)
    case move(spaceID: Int, offset: Int)
    case create(anchorID: Int)
    case remove(spaceID: Int)
    var isFocus: Bool { if case .focus = self { return true }; return false }
}

@MainActor
final class YabaiClient {
    typealias Runner = (String, [String]) async throws -> Data
    typealias Register = (String, @escaping () -> Void) -> Int32?
    static let events = ["space_changed", "space_created", "space_destroyed", "display_changed",
                         "display_added", "display_removed", "display_moved", "display_resized",
                         "window_focused", "window_created", "window_destroyed",
                         "window_minimized", "window_deminimized",
                         "mission_control_exit", "dock_did_restart"]
    static let ownedEvents = events + ["window_moved", "window_resized", "window_title_changed"]
    static let topologyEvents = Set(["display_added", "display_removed", "display_moved", "display_resized"])
    // Full window serialization includes WindowServer reads unrelated to this UI.
    static let windowFields = "id,pid,app,title,subrole,display,space,has-focus,is-visible,is-floating,is-sticky,is-hidden,is-minimized,stack-index,frame"
    static let spaceFields = "id,index,label,display,type,has-focus,is-visible,windows"
    static let displayFields = "id,index,uuid,has-focus"
    static let refreshName = "user.uid.\(getuid()).dev.gladio.yabai-menu.refresh"

    let path: String
    var onUpdate: ((Snapshot?, ConnectionStatus) -> Void)?
    var onMouseUp: (() -> Void)?
    private(set) var snapshot: Snapshot?
    private(set) var status = ConnectionStatus()
    private let run: Runner
    private let register: Register
    private let displaysAwake: () -> Bool
    private let windowEvents: YabaiWindowEvents?
    private let frontmostPID: () -> pid_t?
    private let readFocus: (Int32) -> Int?
    private let notification: String
    private let listenForABar: Bool
    private var tokens: [Int32] = []
    private var notificationsReady = false
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var observesSystem = false
    private var applicationPolicyObservers: [pid_t: (NSRunningApplication, NSKeyValueObservation)] = [:]
    private var daemonMonitor: DaemonMonitor?
    private var observesWindows = false
    private var focusToken: Int32?
    private var lastActivatedPID: pid_t?
    private var quietTask: Task<Void, Never>?
    private var deferredSince: UInt64?
    private var deferredPublication = false
    private var resolvingDeferredFocus = false
    private var mouseUpMonitors: [Any] = []
    private let leftButtonDown: () -> Bool
    var delayAutomaticFocus: Bool {
        didSet { if oldValue != delayAutomaticFocus { rescheduleDeferredWork() } }
    }
    private var lastActivity: UInt64 = 0
    // Latest concrete window ID, whether it came from AX, and whether an app activated meanwhile.
    private struct DeferredFocus { var id: Int?; var native = false; var activation = false }
    private var deferredFocus: DeferredFocus?
    private var deferredScope: RefreshScope?
    private var deferredWindowChange = false
    static let quietPeriod: UInt64 = 300_000_000
    static let maxDeferral: UInt64 = 3_000_000_000
    // Covered by AX focus events and NSWorkspace Space notifications when Accessibility is available.
    static let nativeFocusEvents = ["window_focused", "display_changed", "space_changed"]
    enum RefreshScope: Equatable { case focus(Int?), windows, full }
    private var pendingRefresh: RefreshScope?
    private var pendingRefreshIsAutomatic = false
    private var requestRevision = 0
    private var spaceRevision = 0
    private var hasFullSnapshot = false
    private struct NativeTitle {
        let pid: pid_t
        let element: AXUIElement
        var title: String
        var revision: Int
    }
    private var nativeTitles: [Int: NativeTitle] = [:]
    private var nativeTitleRevision = 0
    private var debounce: DispatchWorkItem?
    private var retry: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var connectionTask: Task<Void, Never>?
    private var actionTask: Task<Void, Never>?
    private var pendingActions: [YabaiAction] = []
    private var generation = 0
    private var retryCount = 0
    private var stopped = true
    private var signalsReady = false
    private var queryError: String?
    private var eventError: String?
    private var monitorError: String?
    private var windowObservationError: String?
    private var subscriptionsFailed = false
    private var subscriptionsConfirmed = false
    private var displaySleeping = false

    init(path: String, notification: String? = nil,
         run: @escaping Runner = { try await Command.run($0, $1) },
         register: Register? = nil,
         windowEvents: YabaiWindowEvents? = YabaiWindowEvents(),
         frontmostPID: @escaping () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier },
         readFocus: @escaping (Int32) -> Int? = { token in
             var id: UInt64 = 0
             guard notify_get_state(token, &id) == NOTIFY_STATUS_OK, id > 0, id <= UInt64(UInt32.max) else { return nil }
             return Int(id)
         },
         displaysAwake: @escaping () -> Bool = {
             var active: UInt32 = 0
             CGGetActiveDisplayList(0, nil, &active)
             return active > 0
         },
         delayAutomaticFocus: Bool = true,
         leftButtonDown: @escaping () -> Bool = YabaiWindowEvents.isLeftButtonDown) {
        self.delayAutomaticFocus = delayAutomaticFocus
        self.leftButtonDown = leftButtonDown
        self.path = path
        self.run = run
        self.register = register ?? Self.registerNotification
        self.displaysAwake = displaysAwake
        self.windowEvents = windowEvents
        self.frontmostPID = frontmostPID
        self.readFocus = readFocus
        self.notification = notification ?? Self.refreshName
        listenForABar = notification == nil
    }

    func start(observeSystem: Bool = true) {
        guard stopped else { return }
        stopped = false
        observesSystem = observeSystem
        if observeSystem {
            if let monitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp, handler: { [weak self] _ in
                Task { @MainActor in self?.resumeDeferredAfterMouseUp() }
            }) { mouseUpMonitors.append(monitor) }
            if let monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp, handler: { [weak self] event in
                Task { @MainActor in self?.resumeDeferredAfterMouseUp() }
                return event
            }) { mouseUpMonitors.append(monitor) }
            displaySleeping = !displaysAwake()
            lastActivatedPID = frontmostPID()
            startWindowObservation()
            let workspace = NSWorkspace.shared.notificationCenter
            let activation = workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                Task { @MainActor in self?.handleAppNotification(note) }
            }
            observers.append((workspace, activation))
            observe(workspace, NSWorkspace.activeSpaceDidChangeNotification) { [weak self] in self?.handleActiveSpaceChange() }
            for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                         NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification] {
                observe(workspace, name) { [weak self] in self?.scheduleRefresh() }
            }
            observe(workspace, NSWorkspace.didWakeNotification) { [weak self] in self?.reconnect(force: true) }
            observe(workspace, NSWorkspace.screensDidWakeNotification) { [weak self] in self?.screenChanged(sleeping: false) }
            observe(workspace, NSWorkspace.screensDidSleepNotification) { [weak self] in self?.screenChanged(sleeping: true) }
            observe(.default, NSApplication.didChangeScreenParametersNotification) { [weak self] in self?.displayConfigurationChanged() }
            let monitor = DaemonMonitor { [weak self] identity in self?.daemonChanged(available: identity != nil) }
            daemonMonitor = monitor
            do { try monitor.start() }
            catch { monitorError = error.localizedDescription }
        }
        reconnect()
    }

    func startWindowObservation() {
        observesWindows = true
        subscriptionsConfirmed = false
        windowEvents?.start { [weak self] event in
            guard let self, !stopped, !displaySleeping else { return }
            switch event {
            case .moved: scheduleMoveRefresh()
            case .focused(let id, _): scheduleFocusRefresh(id, native: true)
            case .titleChanged(let id, let pid, let element, let title): applyNativeTitle(id: id, pid: pid, element: element, title: title)
            case .resynchronized: scheduleRefresh()
            case .permissionLost:
                subscriptionsConfirmed = false
                nativeTitles.removeAll()
                // Re-register yabai's focus/display/Space signals that AX events had replaced.
                reconnect(force: true)
            case .subscriptionStatus(let complete):
                let wasFailed = subscriptionsFailed
                subscriptionsConfirmed = true
                subscriptionsFailed = !complete
                updateObservationStatus()
                if complete { completeRecoveryIfHealthy() }
                else { scheduleRetry() }
                if wasFailed != subscriptionsFailed { publish(automatic: true) }
            }
        }
        updateObservationStatus()
    }

    // Same activation deduplication and targeted focus path as a-bar.
    func handleAppNotification(_ note: Notification) {
        guard !stopped else { return }
        let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier ?? frontmostPID()
        guard pid != lastActivatedPID else { return }
        lastActivatedPID = pid
        scheduleFocusRefresh(nil)
    }

    private func updateApplicationPolicyObservers(_ windows: [Window]) {
        let pids = Set(windows.lazy.filter(\.canSupplyBarIcon).map(\.pid))
        for pid in Array(applicationPolicyObservers.keys) where !pids.contains(pid) || applicationPolicyObservers[pid]?.0.isTerminated == true {
            if let (app, observation) = applicationPolicyObservers.removeValue(forKey: pid) {
                // AppKit must be able to unregister the live application from its notification table.
                withExtendedLifetime(app) { observation.invalidate() }
            }
        }
        for pid in pids where applicationPolicyObservers[pid] == nil {
            guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { continue }
            // Tray apps can order out persistent windows while changing to accessory mode.
            let observation = app.observe(\.activationPolicy, options: [.old, .new]) { [weak self] app, change in
                guard let from = change.oldValue, let to = change.newValue else { return }
                Task { @MainActor [weak self, weak app] in
                    guard let self, let app, self.applicationPolicyObservers[pid]?.0 === app else { return }
                    self.handleApplicationPolicyChange(pid: pid, from: from, to: to)
                }
            }
            applicationPolicyObservers[pid] = (app, observation)
        }
    }

    func handleApplicationPolicyChange(pid: pid_t, from: NSApplication.ActivationPolicy, to: NSApplication.ActivationPolicy) {
        guard from != to, from == .regular || to == .regular,
              snapshot?.windows.contains(where: { $0.pid == pid && $0.canSupplyBarIcon }) == true else { return }
        scheduleRefresh()
    }

    func requestWindowObservationAccess() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    private func updateObservationStatus() {
        guard observesWindows else { return }
        if windowEvents?.isTrusted != true {
            windowObservationError = "Native window updates need Accessibility access. Enable it in Settings, then Check Connection."
        } else {
            windowObservationError = subscriptionsFailed ? "Native window updates could not subscribe to every app. Use Check Connection to retry." : nil
        }
    }

    private func completeRecoveryIfHealthy() {
        guard hasFullSnapshot, queryError == nil, signalsReady, notificationsReady,
              monitorError == nil, windowObservationError == nil else { return }
        retryCount = 0
        retry?.cancel(); retry = nil
    }

    private func invalidateRefresh() {
        quietTask?.cancel(); quietTask = nil
        deferredFocus = nil; deferredScope = nil; deferredSince = nil
        deferredWindowChange = false
        deferredPublication = false
        resolvingDeferredFocus = false
        refreshTask?.cancel(); refreshTask = nil
        pendingRefresh = nil
        hasFullSnapshot = false
        subscriptionsConfirmed = false
        nativeTitles.removeAll()
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, action: @escaping () -> Void) {
        let observer = center.addObserver(forName: name, object: nil, queue: .main) { _ in
            Task { @MainActor in action() }
        }
        observers.append((center, observer))
    }

    func daemonChanged(available: Bool) {
        guard !stopped else { return }
        generation += 1
        invalidateRefresh()
        pendingActions.removeAll()
        retry?.cancel()
        signalsReady = false
        if available { reconnect(force: true) }
        else {
            queryError = "yabai is not running. Start yabai, or use Check Connection."
            publish()
        }
    }

    func screenChanged(sleeping: Bool) {
        guard !stopped else { return }
        displaySleeping = sleeping
        if sleeping {
            generation += 1
            invalidateRefresh()
            pendingActions.removeAll()
            retry?.cancel()
            retry = nil
            publish()
        } else { reconnect(force: true) }
    }

    func displayConfigurationChanged() {
        let sleeping = !displaysAwake()
        if sleeping != displaySleeping { screenChanged(sleeping: sleeping) }
        else { reconnect(force: true) }
    }

    /// Startup retries are bounded; idle operation never schedules a periodic query.
    func reconnect(force: Bool = false) {
        guard !stopped else { return }
        if connectionTask != nil && !force { return }
        if force { generation += 1; invalidateRefresh(); retryCount = 0; pendingActions.removeAll() }
        updateObservationStatus()
        retry?.cancel()
        retry = nil
        let previous = connectionTask
        let current = generation
        connectionTask = Task {
            await previous?.value
            guard !stopped, current == generation else { return }
            if !notificationsReady {
                tokens.forEach { notify_cancel($0) }
                tokens.removeAll()
                focusToken = nil
                let windowChanged: () -> Void = { [weak self] in self?.deferRefresh(.full, windowChange: true) }
                if let token = register(notification, windowChanged) {
                    tokens.append(token)
                    notificationsReady = true
                }
                else { eventError = "Cannot receive refresh notifications. Use Check Connection to retry." }
                if let token = register(notification + ".events", { [weak self] in self?.scheduleRefresh() }) {
                    tokens.append(token)
                } else { notificationsReady = false }
                if let token = register(notification + ".displays", { [weak self] in self?.displayConfigurationChanged() }) {
                    tokens.append(token)
                } else { notificationsReady = false; eventError = "Cannot receive display notifications." }
                if let token = register(notification + ".window-focused", { [weak self] in
                    guard let self else { return }
                    if let token = focusToken, let id = readFocus(token) { scheduleFocusRefresh(id) }
                    else { scheduleRefresh() }
                }) { focusToken = token; tokens.append(token) }
                if let token = register(notification + ".window-title-changed", { [weak self] in self?.deferRefresh(.windows) }) {
                    tokens.append(token)
                } else if windowEvents?.supportsTitles == false { notificationsReady = false }
                // Existing a-bar/skhd hooks already announce layout, float and cross-Space changes.
                if listenForABar, let token = register("user.uid.\(getuid()).com.jeantinland.a-bar.yabai", windowChanged) {
                    tokens.append(token)
                }
            }
            do {
                struct Signal: Decodable { let label: String?; let event: String; let action: String }
                let data = try await run(path, ["-m", "signal", "--list"])
                let signals = try JSONDecoder().decode([Signal].self, from: data)
                // Old per-move signals fork a shell for every mouse movement; only retire our own labels.
                let titleFallback = windowEvents?.supportsTitles == false
                // With AX focus events, yabai no longer spawns a shell on every focus/display/Space change.
                let replaced = observesWindows && windowEvents?.supportsTitles == true && windowEvents?.isTrusted == true
                    ? Self.nativeFocusEvents : []
                for event in ["window_moved", "window_resized"] + (titleFallback ? [] : ["window_title_changed"]) + replaced {
                    let label = "yabai-menu-\(event)"
                    if signals.contains(where: { $0.label == label }) {
                        guard !stopped, current == generation else { throw CancellationError() }
                        _ = try await run(path, ["-m", "signal", "--remove", label])
                    }
                }
                for event in Self.events.filter({ !replaced.contains($0) }) + (titleFallback ? ["window_title_changed"] : []) {
                    let action: String
                    if Self.topologyEvents.contains(event) {
                        action = "/usr/bin/notifyutil -p \(notification).displays"
                    } else if event == "window_minimized" || event == "window_deminimized" {
                        action = "/usr/bin/notifyutil -p \(notification)"
                    } else if event == "window_focused", focusToken != nil {
                        let focus = notification + ".window-focused"
                        action = "/usr/bin/notifyutil -z 0 -s \(focus) \"$YABAI_WINDOW_ID\" -p \(focus)"
                    } else if event == "window_title_changed" {
                        action = "/usr/bin/notifyutil -p \(notification).window-title-changed"
                    } else { action = "/usr/bin/notifyutil -p \(notification).events" }
                    guard !stopped, current == generation else { throw CancellationError() }
                    let label = "yabai-menu-\(event)"
                    if signals.contains(where: { $0.label == label && $0.event == event && $0.action == action }) { continue }
                    // yabai replaces an existing signal with the same label atomically.
                    _ = try await run(path, ["-m", "signal", "--add", "event=\(event)", "action=\(action)", "label=\(label)"])
                }
                guard !stopped, current == generation else { return }
                signalsReady = true
                eventError = notificationsReady ? nil : "Cannot receive refresh notifications."
                if !notificationsReady { scheduleRetry() }
            } catch {
                guard !stopped, current == generation else { return }
                signalsReady = false
                eventError = "Event registration failed. \(error.localizedDescription)"
                scheduleRetry()
            }
            guard !stopped, current == generation else { return }
            connectionTask = nil
            publish()
            refresh()
        }
    }

    private func scheduleRetry() {
        guard retry == nil, retryCount < 3 else { return }
        let delay = UInt64(1 << retryCount) * 1_000_000_000
        retryCount += 1
        retry = Task {
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
            guard !stopped, !Task.isCancelled else { return }
            retry = nil
            reconnect()
        }
    }

    // Explicit bar actions refresh promptly instead of waiting for interaction to go quiet.
    func refreshAfterAction() {
        guard !stopped, debounce == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.debounce = nil
            self?.refresh()
        }
        debounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    // Ported from a-bar's refresh queue: full > windows > latest focus.
    private func enqueueRefresh(_ scope: RefreshScope, automatic: Bool) {
        pendingRefreshIsAutomatic = automatic && (pendingRefresh == nil || pendingRefreshIsAutomatic)
        if scope == .full || pendingRefresh == nil { pendingRefresh = scope }
        else if pendingRefresh != .full, scope == .windows || pendingRefresh != .windows { pendingRefresh = scope }
    }

    // Automatic events: yabai signals, workspace notifications, AX focus/moves and the a-bar hook.
    func scheduleRefresh() { deferRefresh(.full) }
    /// `native`: the ID came from an AX focus event. Apps also report panels, popovers and other
    /// windows yabai does not manage; when such an ID cannot be applied locally it is ignored
    /// instead of costing yabai a focus query plus a full refresh. Real new windows and Space
    /// switches still arrive through yabai's window signals and NSWorkspace.
    func scheduleFocusRefresh(_ id: Int?, native: Bool = false) {
        guard !stopped, !displaySleeping else { return }
        var focus = deferredFocus ?? DeferredFocus()
        if let id { focus.id = id; focus.native = native } else { focus.activation = true }
        deferredFocus = focus
        deferRefresh(.focus(id))
    }
    func scheduleMoveRefresh() { deferRefresh(.windows) }

    func handleActiveSpaceChange() {
        spaceRevision &+= 1
        deferRefresh(.full, windowChange: true)
    }

    func deferRefresh(_ scope: RefreshScope, windowChange: Bool = false) {
        guard !stopped, !displaySleeping else { return }
        if case .focus = scope {
            requestRevision += 1
            if case .focus? = pendingRefresh { pendingRefresh = nil }
            if deferredFocus == nil { deferredFocus = DeferredFocus() }
        } else if deferredScope != .full {
            deferredScope = scope
        }
        // A completed window change can also cover a pending focus or move refresh.
        let expedite = windowChange && !deferredWindowChange
        if windowChange { deferredWindowChange = true }
        noteDeferredActivity(reschedule: expedite)
    }

    private func noteDeferredActivity(reschedule: Bool = false) {
        lastActivity = DispatchTime.now().uptimeNanoseconds
        if deferredSince == nil { deferredSince = lastActivity }
        if reschedule { rescheduleDeferredWork() }
        else { scheduleDeferredWork() }
    }

    func resumeDeferredAfterMouseUp() {
        guard !leftButtonDown() else { return }
        onMouseUp?()
        windowEvents?.resumeAfterMouseUp()
        rescheduleDeferredWork()
    }

    private func rescheduleDeferredWork() {
        quietTask?.cancel()
        quietTask = nil
        scheduleDeferredWork()
    }

    private func scheduleDeferredWork() {
        guard !stopped, !displaySleeping, quietTask == nil, !resolvingDeferredFocus,
              let first = deferredSince else { return }
        let current = generation
        quietTask = Task { [weak self] in
            while let self, !stopped, !displaySleeping, current == generation, !Task.isCancelled {
                let now = DispatchTime.now().uptimeNanoseconds
                let delay = !deferredWindowChange && (deferredScope != nil || (deferredFocus != nil && delayAutomaticFocus))
                    ? Self.quietPeriod : 0
                let quiet = now &- lastActivity, waited = now &- first
                let wait: UInt64
                if leftButtonDown() {
                    // A missed mouse-up can only wake the timer while there is work to deliver.
                    wait = Self.quietPeriod
                } else if quiet >= delay || waited >= Self.maxDeferral {
                    quietTask = nil
                    guard refreshTask == nil else { return }
                    let focus = deferredFocus, scope = deferredScope
                    deferredFocus = nil; deferredScope = nil; deferredSince = nil
                    deferredWindowChange = false
                    if let scope {
                        refresh(focus != nil ? .full : scope, automatic: true)
                    } else if let focus {
                        resolvingDeferredFocus = true
                        await resolveFocus(focus, generation: current)
                        guard current == generation else { return }
                        resolvingDeferredFocus = false
                        flushDeferredPublication()
                        scheduleDeferredWork()
                    } else {
                        flushDeferredPublication()
                    }
                    return
                } else {
                    wait = min(delay - quiet, Self.maxDeferral - waited)
                }
                do { try await Task.sleep(nanoseconds: wait) } catch { return }
            }
        }
    }

    private func flushDeferredPublication() {
        guard deferredPublication, refreshTask == nil, deferredSince == nil else { return }
        publish(automatic: true)
    }

    private func holdAutomaticRefresh(_ scope: RefreshScope, revision: Int) -> Bool {
        guard leftButtonDown() else { return false }
        requeueAutomaticRefresh(scope, revision: revision)
        return true
    }

    private func requeueAutomaticRefresh(_ scope: RefreshScope, revision: Int) {
        if case .focus(let id) = scope {
            if revision == requestRevision, deferredFocus == nil { scheduleFocusRefresh(id) }
        } else {
            deferRefresh(scope)
        }
    }

    /// Applies focus to the current snapshot without a yabai query, across displays too, and asks
    /// yabai only when the snapshot cannot prove the result for a yabai or activation event.
    private func resolveFocus(_ focus: DeferredFocus, generation current: Int) async {
        func apply(_ target: Int, owner front: pid_t) -> Bool {
            guard hasFullSnapshot, refreshTask == nil, pendingRefresh == nil, frontmostPID() == front,
                  let next = snapshot?.locallyFocusing(id: target, pid: front) else { return false }
            requestRevision += 1
            if snapshot != next { snapshot = next; status.lastUpdated = Date(); publish(automatic: true) }
            return true
        }
        if let front = frontmostPID() {
            if let id = focus.id, apply(id, owner: front) { return }
            // App activation: ask the app once, on the AX thread, now that interaction has gone quiet.
            if focus.activation {
                let revision = requestRevision
                let result = await windowEvents?.readFocusedWindow(pid: front) ?? .value(nil)
                guard !stopped, !displaySleeping, current == generation, revision == requestRevision else { return }
                guard case .value(let read) = result, !leftButtonDown() else {
                    deferredFocus = focus
                    deferRefresh(.focus(focus.id))
                    return
                }
                if let read, apply(read, owner: front) { return }
            }
        }
        guard !stopped, !displaySleeping, current == generation else { return }
        // An unmanaged AX window alone changes nothing yabai would report.
        if focus.native && !focus.activation { return }
        refresh(.focus(focus.activation ? nil : focus.id), automatic: true)
    }

    func refresh(_ requestedScope: RefreshScope = .full, automatic: Bool = false) {
        guard !stopped, !displaySleeping else { return }
        if automatic, holdAutomaticRefresh(requestedScope, revision: requestRevision) { return }
        requestRevision += 1
        if requestedScope == .full {
            // A full snapshot covers every deferred event recorded so far.
            quietTask?.cancel(); quietTask = nil
            deferredFocus = nil; deferredScope = nil; deferredSince = nil
            deferredWindowChange = false
            hasFullSnapshot = false
        }
        enqueueRefresh(requestedScope, automatic: automatic)
        guard refreshTask == nil else { return }
        let current = generation
        refreshTask = Task {
            defer {
                if current == generation {
                    refreshTask = nil
                    flushDeferredPublication()
                    scheduleDeferredWork()
                }
            }
            while let requested = pendingRefresh {
                guard !stopped, !displaySleeping, current == generation, !Task.isCancelled else { return }
                let automatic = pendingRefreshIsAutomatic
                pendingRefresh = nil
                let scope = hasFullSnapshot ? requested : .full
                let revision = requestRevision, titleRevision = nativeTitleRevision, spaceAtStart = spaceRevision
                if automatic, holdAutomaticRefresh(scope, revision: revision) { continue }
                do {
                    var next: Snapshot
                    var freshWindowID: Int?
                    switch scope {
                    case .focus(let id):
                        let data = try await run(path, ["-m", "query", "--windows", Self.windowFields, "--window"] + (id.map { [String($0)] } ?? []))
                        let window: Window = try await Self.decode(data)
                        guard !stopped, !displaySleeping, current == generation, !Task.isCancelled else { return }
                        guard revision == requestRevision || pendingRefresh == .focus(window.id) else { continue }
                        guard window.focused, window.pid == frontmostPID(), id == nil || window.id == id,
                              let patched = snapshot?.updatingFocus(window) else { enqueueRefresh(.full, automatic: automatic); continue }
                        next = patched; freshWindowID = window.id
                    case .full:
                        async let displays = run(path, ["-m", "query", "--displays", Self.displayFields])
                        async let spaces = run(path, ["-m", "query", "--spaces", Self.spaceFields])
                        async let windows = run(path, ["-m", "query", "--windows", Self.windowFields])
                        next = try await Self.decodeSnapshot(spaces: spaces, windows: windows, displays: displays)
                        guard !stopped, !displaySleeping, current == generation, !Task.isCancelled else { return }
                    case .windows:
                        let data = try await run(path, ["-m", "query", "--windows", Self.windowFields])
                        let windows: [Window] = try await Self.decode(data)
                        let filtered = windows.filter { $0.pid != getpid() }
                        guard !stopped, !displaySleeping, current == generation, !Task.isCancelled else { return }
                        guard pendingRefresh != .full, let previous = snapshot, canApplyTitleUpdate(filtered) else {
                            enqueueRefresh(.full, automatic: automatic); continue
                        }
                        next = try Snapshot(spaces: previous.spaces, windows: filtered, displays: previous.displays)
                    }
                    if automatic, holdAutomaticRefresh(scope, revision: revision) { continue }
                    guard let reconciled = await reconcileNativeTitles(next, startedAt: titleRevision,
                        freshWindowID: freshWindowID, pruneMissing: scope == .full,
                        generation: current, automatic: automatic) else {
                        guard automatic, !stopped, !displaySleeping, current == generation, !Task.isCancelled else { return }
                        requeueAutomaticRefresh(scope, revision: revision)
                        continue
                    }
                    next = reconciled
                    if automatic, holdAutomaticRefresh(scope, revision: revision) { continue }
                    if case .focus = scope, revision != requestRevision {
                        // App activation and the matching window notification can describe the same click.
                        guard let freshWindowID, pendingRefresh == .focus(freshWindowID),
                              next.focusedWindow?.pid == frontmostPID() else { continue }
                        pendingRefresh = nil
                    }
                    if scope == .windows, pendingRefresh == .full { continue }
                    guard !stopped, !displaySleeping, current == generation, !Task.isCancelled else { return }
                    if let previous = snapshot, scope == .full || scope == .windows {
                        next.rememberOrderedOutWindows(from: previous, learn: scope == .full && spaceAtStart == spaceRevision)
                    }
                    if scope == .full {
                        hasFullSnapshot = true
                        if observesSystem { updateApplicationPolicyObservers(next.windows) }
                        if observesWindows {
                            subscriptionsConfirmed = false
                            windowEvents?.update(next.windows)
                            updateObservationStatus()
                        }
                    }
                    snapshot = next
                    status.lastUpdated = Date()
                    queryError = nil
                    completeRecoveryIfHealthy()
                    publish(automatic: automatic)
                } catch {
                    guard !stopped, !displaySleeping, current == generation, !Task.isCancelled else { return }
                    if case .focus = scope, revision != requestRevision { continue }
                    if automatic, holdAutomaticRefresh(scope, revision: revision) { continue }
                    if case .focus = scope {
                        // The desktop has no focused window; confirm with a full snapshot before declaring a disconnect.
                        enqueueRefresh(.full, automatic: automatic)
                        continue
                    }
                    hasFullSnapshot = false
                    queryError = "Cannot read yabai state. \(error.localizedDescription)"
                    publish(automatic: automatic)
                    if scope != .full { enqueueRefresh(.full, automatic: automatic) }
                    else { scheduleRetry() }
                }
            }
        }
    }

    // Preserve a-bar's title revision/PID reconciliation across in-flight reads.
    func applyNativeTitle(id: Int, pid: pid_t, element: AXUIElement, title: String?) {
        guard !stopped, !displaySleeping, id > 0, id <= Int(UInt32.max), pid > 0 else { return }
        let matches = snapshot?.windows.indices.filter { snapshot!.windows[$0].id == id } ?? []
        guard matches.count <= 1, matches.first.map({ snapshot!.windows[$0].pid == pid }) ?? true else { return }
        guard let title else { nativeTitles.removeValue(forKey: id); scheduleMoveRefresh(); return }
        nativeTitleRevision += 1
        nativeTitles[id] = NativeTitle(pid: pid, element: element, title: title, revision: nativeTitleRevision)
        guard let index = matches.first else { scheduleRefresh(); return }
        var next = snapshot!
        next.windows[index] = next.windows[index].replacingTitle(title)
        if snapshot != next { snapshot = next; publish(automatic: true) }
    }

    private func reconcileNativeTitles(_ state: Snapshot, startedAt revision: Int,
                                       freshWindowID: Int?, pruneMissing: Bool, generation currentGeneration: Int,
                                       automatic: Bool) async -> Snapshot? {
        var next = state
        for window in state.windows where freshWindowID == nil || window.id == freshWindowID {
            guard let old = nativeTitles[window.id], old.pid == window.pid else { continue }
            if old.title == window.title { nativeTitles.removeValue(forKey: window.id); continue }
            if automatic, leftButtonDown() { return nil }
            let result = await windowEvents?.readTitle(old.element, automatic: automatic) ?? .value(nil)
            guard !stopped, !displaySleeping, currentGeneration == generation, !Task.isCancelled,
                  case .value(let confirmed) = result, !automatic || !leftButtonDown() else { return nil }
            guard var current = nativeTitles[window.id], current.revision == old.revision else { continue }
            guard let confirmed else { nativeTitles.removeValue(forKey: window.id); continue }
            if current.title != confirmed {
                nativeTitleRevision += 1; current.title = confirmed; current.revision = nativeTitleRevision
                nativeTitles[window.id] = current
            }
            if confirmed == window.title { nativeTitles.removeValue(forKey: window.id) }
        }
        for index in next.windows.indices {
            let window = next.windows[index]
            if let title = nativeTitles[window.id], title.pid == window.pid { next.windows[index] = window.replacingTitle(title.title) }
        }
        if pruneMissing {
            nativeTitles = nativeTitles.filter { id, title in
                title.revision > revision || next.windows.contains { $0.id == id && $0.pid == title.pid }
            }
        }
        return next
    }

    private func canApplyTitleUpdate(_ windows: [Window]) -> Bool {
        guard let snapshot, snapshot.windows.count == windows.count else { return false }
        var previous: [Int: Window] = [:]
        for window in snapshot.windows { guard previous.updateValue(window, forKey: window.id) == nil else { return false } }
        for window in windows {
            guard let old = previous.removeValue(forKey: window.id), old.pid == window.pid,
                  old.space == window.space, old.display == window.display, old.focused == window.focused,
                  old.visible == window.visible, old.minimized == window.minimized,
                  old.hidden == window.hidden, old.sticky == window.sticky else { return false }
        }
        return previous.isEmpty
    }

    nonisolated private static func decode<T: Decodable>(_ data: Data) async throws -> T {
        try Task.checkCancellation()
        return try Snapshot.decode(T.self, from: data)
    }

    nonisolated private static func decodeSnapshot(spaces: Data, windows: Data, displays: Data) async throws -> Snapshot {
        try Task.checkCancellation()
        return try Snapshot(spaces: spaces, windows: windows, displays: displays, excludingPID: getpid())
    }

    func focus(space: Int?, window: Int?) {
        let id = space.flatMap { index in snapshot?.spaces.first { $0.index == index }?.id }
        guard space == nil || id != nil else { reportActionError("That Space is no longer available."); return }
        perform(.focus(spaceID: id, window: window))
    }

    func perform(_ action: YabaiAction) {
        guard !stopped, !displaySleeping, status.mode == .live || status.mode == .limited else { return }
        if action.isFocus, pendingActions.last?.isFocus == true { pendingActions.removeLast() }
        pendingActions.append(action)
        status.actionError = nil
        guard actionTask == nil else { publish(); return }
        status.isSwitching = true
        publish()
        actionTask = Task {
            while !stopped, !displaySleeping, !pendingActions.isEmpty {
                let current = generation
                let next = pendingActions.removeFirst()
                do { try await execute(next, generation: current) }
                catch is CancellationError { }
                catch {
                    if !stopped, current == generation { status.actionError = "The selected action failed. \(error.localizedDescription)" }
                }
                // A display focus may have succeeded even if the following mutation failed.
                if !stopped, !displaySleeping, current == generation { refreshAfterAction() }
            }
            actionTask = nil
            status.isSwitching = false
            if !stopped { publish() }
        }
    }

    private func execute(_ action: YabaiAction, generation current: Int) async throws {
        func check() throws {
            guard !stopped, !displaySleeping, generation == current else { throw CancellationError() }
        }
        func send(_ args: [String]) async throws {
            try check()
            _ = try await run(path, args)
            try check()
        }
        if case .toggleFloat(let window, let pid) = action {
            struct Focus: Decodable {
                let id: Int
                let pid: Int32
            }
            // The bar may still show the previous focus during the existing refresh delay.
            try check()
            let data = try await run(path, ["-m", "query", "--windows", "id,pid", "--window"])
            let focused = try Snapshot.decode(Focus.self, from: data)
            guard focused.id == window, focused.pid == pid else {
                throw MenuError.message("The focused window changed. Click its layout icon again.")
            }
            try await send(["-m", "window", String(window), "--toggle", "float"])
            return
        }
        // Space indices change after swaps and deletion; resolve a stable ID immediately before acting.
        try check()
        let data = try await run(path, ["-m", "query", "--spaces"])
        try check()
        let spaces = try Snapshot(spaces: data, windows: Data("[]".utf8)).spaces
        func target(_ id: Int) throws -> Space {
            guard let space = spaces.first(where: { $0.id == id }) else {
                throw MenuError.message("That Space no longer exists. Choose it again from the updated menu.")
            }
            return space
        }
        switch action {
        case .toggleFloat: break
        case .focus(let id, let window):
            if let id {
                let space = try target(id)
                do { try await send(["-m", "space", "--focus", String(space.index)]) }
                catch MenuError.alreadyFocusedSpace { try check() }
            }
            if pendingActions.first?.isFocus == true { return }
            if let window { try await send(["-m", "window", "--focus", String(window)]) }
        case .rename(let id, let label):
            let space = try target(id)
            guard label.utf8.count <= 1024, !label.contains("\0") else { throw MenuError.message("The Space label is too long or contains an invalid character.") }
            try await send(["-m", "space", String(space.index), "--label", label])
        case .move(let id, let offset):
            let space = try target(id)
            guard [-1, 1].contains(offset), let position = spaces.firstIndex(where: { $0.id == id }),
                  spaces.indices.contains(position + offset) else { throw MenuError.message("There is no Space in that direction.") }
            try await send(["-m", "space", String(space.index), "--swap", String(spaces[position + offset].index)])
        case .create(let anchorID):
            let space = try target(anchorID)
            try await send(["-m", "display", "--focus", String(space.display)])
            try await send(["-m", "space", "--create"])
        case .remove(let id):
            let space = try target(id)
            try await send(["-m", "display", "--focus", String(space.display)])
            let updated = try await run(path, ["-m", "query", "--spaces"])
            try check()
            guard let currentSpace = try Snapshot(spaces: updated, windows: Data("[]".utf8)).spaces.first(where: { $0.id == id }),
                  currentSpace.display == space.display else { throw MenuError.message("That Space changed while the display was being focused. Please try again.") }
            try await send(["-m", "space", String(currentSpace.index), "--destroy"])
        }
    }

    func dismissActionError() { status.actionError = nil; publish() }
    func reportActionError(_ message: String) { status.actionError = message; publish() }

    var diagnosticLines: [String] {
        let trusted = windowEvents?.isTrusted
        let subscriptions: String
        if stopped { subscriptions = "stopped" }
        else if displaySleeping { subscriptions = "suspended" }
        else if windowEvents == nil { subscriptions = "unavailable" }
        else if !observesWindows { subscriptions = "not started" }
        else if trusted != true { subscriptions = "permission required" }
        else if !hasFullSnapshot || !subscriptionsConfirmed { subscriptions = "pending" }
        else { subscriptions = subscriptionsFailed ? "failed" : "active" }

        // 命令错误可能含窗口标题或凭据，诊断只导出固定类别。
        let errors = [(queryError, "state query failed"), (eventError, "signal/notification setup failed"),
                      (monitorError, "daemon monitor failed"), (windowObservationError, "native window observation unavailable"),
                      (status.actionError, "Space/window action failed")].compactMap { $0.0 == nil ? nil : $0.1 }
        return ["Accessibility: \(trusted.map { $0 ? "granted" : "denied" } ?? "unavailable")",
                "Native window subscriptions: \(subscriptions)",
                "Yabai signals: \(stopped ? "stopped" : (signalsReady ? "ready" : "not ready"))",
                "Refresh notifications: \(notificationsReady ? "ready" : "not ready")",
                "Daemon monitor: \(stopped ? "stopped" : (monitorError != nil ? "failed" : (daemonMonitor == nil ? "not started" : "active")))",
                "Errors: \(errors.isEmpty ? "none" : errors.joined(separator: "; "))"]
    }

    private func publish(automatic: Bool = false) {
        if automatic, leftButtonDown() {
            deferredPublication = true
            noteDeferredActivity()
            return
        }
        if deferredPublication, deferredFocus == nil, deferredScope == nil {
            quietTask?.cancel(); quietTask = nil; deferredSince = nil
        }
        deferredPublication = false
        status.mode = displaySleeping ? .suspended : (queryError != nil ? .disconnected : (snapshot == nil ? .connecting : (signalsReady && notificationsReady && monitorError == nil && windowObservationError == nil ? .live : .limited)))
        status.detail = displaySleeping ? nil : (queryError ?? eventError ?? monitorError ?? windowObservationError)
        onUpdate?(snapshot, status)
    }

    func stop() async {
        guard !stopped else { return }
        stopped = true
        generation += 1
        let previousRefresh = refreshTask
        invalidateRefresh()
        pendingActions.removeAll()
        retry?.cancel()
        retry = nil
        debounce?.cancel()
        debounce = nil
        windowEvents?.stop()
        observesSystem = false
        for (_, observation) in applicationPolicyObservers.values { observation.invalidate() }
        applicationPolicyObservers.removeAll()
        observesWindows = false
        subscriptionsFailed = false
        daemonMonitor?.stop()
        observers.forEach { $0.0.removeObserver($0.1) }
        observers.removeAll()
        mouseUpMonitors.forEach(NSEvent.removeMonitor)
        mouseUpMonitors.removeAll()
        tokens.forEach { notify_cancel($0) }
        tokens.removeAll()
        focusToken = nil
        notificationsReady = false
        await connectionTask?.value
        await previousRefresh?.value
        await actionTask?.value
        connectionTask = nil
        refreshTask = nil
        actionTask = nil
        await withTaskGroup(of: Void.self) { group in
            for event in Self.ownedEvents {
                let path = path, run = run
                group.addTask { _ = try? await run(path, ["-m", "signal", "--remove", "yabai-menu-\(event)"]) }
            }
        }
    }

    private static func registerNotification(_ name: String, handler: @escaping () -> Void) -> Int32? {
        var token: Int32 = -1
        let result = notify_register_dispatch(name, &token, .main) { _ in Task { @MainActor in handler() } }
        return result == NOTIFY_STATUS_OK ? token : nil
    }
}
