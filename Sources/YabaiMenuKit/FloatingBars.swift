// SPDX-License-Identifier: GPL-3.0-only
// 代码目的：在各显示器上承载独立、可停靠或拖动的状态条。
//
// 代码逻辑：
// 1. 用稳定屏幕 ID 对应 yabai 的显示器序号，共享同一份快照。
// 2. 复用原生按钮视图，不因数据刷新重建窗口。
// 3. 拖动结束后保存每屏位置，屏幕变化时校正边界。
//
// 必需输入：快照、外观设置及操作回调。
// 预期输出：每屏一个非激活窗口，不增加周期查询或抢占键盘焦点。
import AppKit

struct BarScreen: Equatable {
    let id: UInt32
    let index: Int
    let key: String
    let visibleFrame: NSRect
    let screenFrame: NSRect

    static func connected(to snapshot: Snapshot) -> [Self] {
        NSScreen.screens.compactMap { screen in
            guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value,
                  let display = snapshot.displays.first(where: { $0.id == id }) else { return nil }
            return Self(id: id, index: display.index, key: display.uuid ?? String(id), visibleFrame: screen.visibleFrame, screenFrame: screen.frame)
        }
    }

    fileprivate func bounds(includingMenuBar: Bool, includingDock: Bool) -> NSRect {
        if includingDock { return screenFrame }
        var bounds = visibleFrame.insetBy(dx: 8, dy: 8)
        if includingMenuBar { bounds.size.height = screenFrame.maxY - bounds.minY }
        return bounds
    }

    func frame(size: NSSize, position: NSPoint, includingMenuBar: Bool = false, includingDock: Bool = false, anchorTop: Bool = false) -> NSRect {
        let bounds = bounds(includingMenuBar: includingMenuBar, includingDock: includingDock)
        let width = min(size.width, max(1, bounds.width)), height = min(size.height, max(1, bounds.height))
        let x = position.x.isFinite ? min(1, max(0, position.x)) : 0.5
        let y = position.y.isFinite ? min(1, max(0, position.y)) : 1
        let offsetY = anchorTop ? max(0, bounds.height * y - height) : (bounds.height - height) * y
        return NSRect(x: bounds.minX + (bounds.width - width) * x,
                      y: bounds.minY + offsetY, width: width, height: height)
    }

    func position(for frame: NSRect, includingMenuBar: Bool = false, includingDock: Bool = false, anchorTop: Bool = false) -> NSPoint {
        let bounds = bounds(includingMenuBar: includingMenuBar, includingDock: includingDock)
        let x = bounds.width > frame.width ? (frame.minX - bounds.minX) / (bounds.width - frame.width) : 0.5
        let y: CGFloat
        if anchorTop && bounds.height > 0 { y = (frame.maxY - bounds.minY) / bounds.height }
        else { y = bounds.height > frame.height ? (frame.minY - bounds.minY) / (bounds.height - frame.height) : 1 }
        return NSPoint(x: min(1, max(0, x)), y: min(1, max(0, y)))
    }
}

@MainActor
final class FloatingBars {
    @MainActor final class Host {
        let panel: FloatingBarPanel
        let bar = WidgetBarView()
        let handle = BarDragHandle()
        let backdrop = BarBackdropView()
        var screen: BarScreen
        var vertical: Bool?
        var position = NSPoint(x: 0.5, y: 1)
        var includesMenuBar = false
        var includesDock = false
        func updateLevel(floating: Bool) {
            let menuBottom = min(screen.visibleFrame.maxY, screen.screenFrame.maxY - NSStatusBar.system.thickness)
            let level: NSWindow.Level
            if floating && panel.frame.maxY > menuBottom {
                level = .init(rawValue: NSWindow.Level.statusBar.rawValue + 1)
            } else if floating && (panel.frame.minY < screen.visibleFrame.minY ||
                                  panel.frame.minX < screen.visibleFrame.minX || panel.frame.maxX > screen.visibleFrame.maxX ||
                                  panel.frame.minY <= screen.screenFrame.minY ||
                                  panel.frame.minX <= screen.screenFrame.minX || panel.frame.maxX >= screen.screenFrame.maxX) {
                level = .init(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 1)
            } else { level = .floating }
            if panel.level != level { panel.level = level }
        }
        init(screen: BarScreen) {
            self.screen = screen
            panel = FloatingBarPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.isFloatingPanel = true
            panel.isMovableByWindowBackground = false
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.level = .floating
            panel.isExcludedFromWindowsMenu = true
            panel.title = "Yabai Menu · Display \(screen.index)"
            panel.contentView?.addSubview(backdrop)
            panel.contentView?.addSubview(handle)
            panel.contentView?.addSubview(bar)
        }
    }
    private(set) var hosts: [UInt32: Host] = [:]
    var onDragFinished: (() -> Void)?
    private let defaults: UserDefaults
    private let screens: (Snapshot) -> [BarScreen]

    init(defaults: UserDefaults = .standard, screens: @escaping (Snapshot) -> [BarScreen] = BarScreen.connected) {
        self.defaults = defaults
        self.screens = screens
    }

    func update(_ snapshot: Snapshot, settings: AppSettings, status: ConnectionStatus,
                icon: (Window) -> NSImage?, menu: @escaping (BarTarget) -> NSMenu?, select: @escaping (BarTarget) -> Void) {
        guard settings.effectivePlacement != .menuBar else { close(); return }
        let connected = screens(snapshot)
        let verticalBar = settings.usesVerticalFloatingBar
        let positionKey = verticalBar ? "floatingVerticalPositions" : "floatingPositions"
        let ids = Set(connected.map(\.id))
        for id in Array(hosts.keys) where !ids.contains(id) { hosts.removeValue(forKey: id)?.panel.close() }
        for screen in connected {
            let host: Host
            if let existing = hosts[screen.id] { host = existing; host.screen = screen }
            else {
                host = Host(screen: screen)
                hosts[screen.id] = host
            }
            if host.handle.isDragging { continue }
            if host.vertical != verticalBar {
                host.vertical = verticalBar
                host.position = NSPoint(x: verticalBar ? 1 : 0.5, y: 1)
                host.includesMenuBar = false
                host.includesDock = false
                if let saved = defaults.dictionary(forKey: positionKey)?[screen.key] as? [String: Double],
                   let x = saved["x"], let y = saved["y"], x.isFinite, y.isFinite {
                    host.position = NSPoint(x: x, y: y)
                    host.includesMenuBar = saved["boundsVersion"] == 2 || saved["boundsVersion"] == 3
                    host.includesDock = saved["boundsVersion"] == 3
                }
            }
            host.bar.onSelect = select
            host.bar.contextMenu = menu
            let handleSize: CGFloat = settings.effectivePlacement == .floating ? 18 : 0
            let handleWidth = verticalBar ? 0 : handleSize
            let handleHeight = verticalBar ? handleSize : 0
            let horizontal = CGFloat(settings.barHorizontalPadding), vertical = CGFloat(settings.barVerticalPadding)
            let appearance = settings.colorPreset.appearance
            if host.panel.appearance?.name != appearance?.name { host.panel.appearance = appearance }
            host.backdrop.configure(settings)
            let shadow = settings.barShadow && settings.barBackdrop != .none
            if host.panel.hasShadow != shadow { host.panel.hasShadow = shadow }
            var bounded = settings
            bounded.density = .custom
            let includesMenuBar = settings.placement == .floating && host.includesMenuBar
            let includesDock = settings.placement == .floating && host.includesDock
            let available = screen.bounds(includingMenuBar: includesMenuBar, includingDock: includesDock)
            bounded.customWidth = Int(min(settings.width, max(40, available.width - handleWidth - horizontal * 2)))
            if verticalBar {
                bounded.floatingVerticalWidth = min(settings.floatingVerticalWidth, Int(max(40, available.width - horizontal * 2)))
            }
            host.bar.configure(snapshot, settings: bounded,
                               enabled: status.mode == .live || status.mode == .limited,
                               height: CGFloat(settings.floatingHeight), display: screen.index,
                               verticalLimit: verticalBar ? max(1, available.height - handleHeight - vertical * 2) : nil, icon: icon)
            host.handle.isHidden = handleSize == 0
            host.handle.verticalBar = verticalBar
            host.handle.locked = settings.floatingLocked
            let contextMenu = menu(.menu)
            host.handle.menu = contextMenu
            host.bar.menu = contextMenu
            host.panel.contentView?.menu = contextMenu
            host.handle.didMove = { [weak host] in host?.updateLevel(floating: true) }
            host.handle.didDrag = { [weak self, weak host] in
                guard let self, let host else { return }
                // Keep old normalized positions unchanged until the user actually moves the bar.
                host.includesMenuBar = true
                host.includesDock = true
                host.position = host.screen.position(for: host.panel.frame, includingDock: true, anchorTop: verticalBar)
                host.panel.setFrame(host.screen.frame(size: host.panel.frame.size, position: host.position,
                                                      includingDock: true, anchorTop: verticalBar), display: true)
                host.updateLevel(floating: true)
                var positions = defaults.dictionary(forKey: positionKey) ?? [:]
                positions[host.screen.key] = ["x": host.position.x, "y": host.position.y, "boundsVersion": 3]
                defaults.set(positions, forKey: positionKey)
            }
            host.handle.didEndInteraction = { [weak self] in self?.onDragFinished?() }
            let opacity = CGFloat(settings.floatingOpacity) / 100
            if host.panel.alphaValue != opacity { host.panel.alphaValue = opacity }
            var behavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            if settings.floatingAboveFullscreen { behavior.insert(.fullScreenAuxiliary) }
            // Avoid removing and restoring fullscreen membership on every focus update.
            if host.panel.collectionBehavior != behavior { host.panel.collectionBehavior = behavior }
            let size = NSSize(width: host.bar.frame.width + handleWidth + horizontal * 2,
                              height: host.bar.frame.height + handleHeight + vertical * 2)
            let position = settings.effectivePlacement == .docked ? NSPoint(x: 0.5, y: 1) : host.position
            let frame = screen.frame(size: size, position: position,
                                     includingMenuBar: includesMenuBar, includingDock: includesDock, anchorTop: verticalBar)
            if host.panel.frame != frame { host.panel.setFrame(frame, display: true) }
            host.updateLevel(floating: settings.placement == .floating)
            host.backdrop.frame = NSRect(origin: .zero, size: frame.size)
            if verticalBar {
                host.handle.frame = NSRect(x: horizontal, y: host.bar.frame.height + vertical,
                                           width: host.bar.frame.width, height: handleHeight)
            } else {
                host.handle.frame = NSRect(x: horizontal, y: vertical, width: handleWidth, height: host.bar.frame.height)
            }
            host.bar.frame.origin = NSPoint(x: horizontal + handleWidth, y: vertical)
            if status.mode == .suspended { host.panel.orderOut(nil) }
            else if !host.panel.isVisible { host.panel.orderFrontRegardless() }
        }
    }

    func finishNativeDrags() {
        for host in hosts.values { host.handle.finishNativeDrag() }
    }

    func close() {
        for host in hosts.values { host.panel.close() }
        hosts.removeAll()
    }
}

@MainActor
final class FloatingBarPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    // These panels use explicit screen/slot bounds; AppKit otherwise excludes the menu strip.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

@MainActor
final class BarDragHandle: NSView {
    var verticalBar = false {
        didSet { if verticalBar != oldValue { needsDisplay = true } }
    }
    var locked = false {
        didSet {
            if locked != oldValue { window?.invalidateCursorRects(for: self); needsDisplay = true }
        }
    }
    var didDrag: (() -> Void)?
    var didMove: (() -> Void)?
    var didEndInteraction: (() -> Void)?
    var isDragging: Bool { start != nil }
    private var moved = false
    private var nativeTracking = false
    private var start: (pointer: NSPoint, origin: NSPoint)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func resetCursorRects() { if !locked { addCursorRect(bounds, cursor: .openHand) } }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.secondaryLabelColor.setFill()
        for offset in [-4.0, 0, 4] {
            NSBezierPath(ovalIn: NSRect(x: bounds.midX + (verticalBar ? offset : 0) - 1,
                                       y: bounds.midY + (verticalBar ? 0 : offset) - 1,
                                       width: 2, height: 2)).fill()
        }
        setAccessibilityLabel(locked ? "Floating bar position locked" : "Drag floating bar")
    }
    func beginDrag(at point: NSPoint, native: Bool = false) {
        guard !locked, let window else { return }
        moved = false
        nativeTracking = native
        start = (point, window.frame.origin)
    }
    func drag(to point: NSPoint) {
        guard let start, let window else { return }
        let dx = point.x - start.pointer.x, dy = point.y - start.pointer.y
        guard moved || hypot(dx, dy) >= 3 else { return }
        moved = true
        window.setFrameOrigin(NSPoint(x: start.origin.x + dx, y: start.origin.y + dy))
        didMove?()
    }
    func endDrag() {
        guard start != nil else { return }
        start = nil
        nativeTracking = false
        let didMove = moved
        moved = false
        if didMove { didDrag?() }
        didEndInteraction?()
    }
    func finishNativeDrag() {
        guard nativeTracking, let start else { return }
        nativeTracking = false
        guard let window else { endDrag(); return }
        // AppKit's cached frame lags native dragging; read the final server position once.
        guard let number = CGWindowID(exactly: window.windowNumber), number != 0,
              let windows = CGWindowListCopyWindowInfo(.optionIncludingWindow, number) as? [[String: Any]],
              let info = windows.first,
              (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value == number,
              (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == ProcessInfo.processInfo.processIdentifier,
              let dictionary = info[kCGWindowBounds as String] as? [String: Any],
              let bounds = CGRect(dictionaryRepresentation: dictionary as CFDictionary),
              [bounds.minX, bounds.minY, bounds.width, bounds.height].allSatisfy(\.isFinite),
              bounds.width > 0, bounds.height > 0,
              let top = NSScreen.screens.first?.frame.maxY else {
            // Keep the previous position if the final server frame is unavailable.
            moved = false
            window.setFrameOrigin(start.origin)
            endDrag()
            return
        }
        window.setFrameOrigin(NSPoint(x: bounds.minX, y: top - bounds.maxY))
        moved = window.frame.origin != start.origin
        endDrag()
    }
    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let native = event.timestamp > 0 && NSEvent.pressedMouseButtons & 1 != 0
        beginDrag(at: window.convertPoint(toScreen: event.locationInWindow), native: native)
        if nativeTracking {
            window.level = .init(rawValue: NSWindow.Level.statusBar.rawValue + 1)
            window.performDrag(with: event)
        }
    }
    override func mouseDragged(with event: NSEvent) {
        guard !nativeTracking, let window else { return }
        drag(to: window.convertPoint(toScreen: event.locationInWindow))
    }
    override func mouseUp(with event: NSEvent) {
        if nativeTracking { finishNativeDrag(); return }
        if let window { drag(to: window.convertPoint(toScreen: event.locationInWindow)) }
        endDrag()
    }
}
