// SPDX-License-Identifier: GPL-3.0-only
// 代码目的：用原生按钮显示可独立点击的 Spaces 和 Process。
// 代码逻辑：1. 生成窗口布局和分组；2. 按宽度保留焦点并裁减；3. 仅加载可见图标并分发点击。
// 必需输入：快照、外观设置和动作回调。预期输出：支持右键菜单的横向栏或纵向浮动栏。
import AppKit
import CoreText

enum BarTarget: Equatable {
    case space(Int), window(Int, Int?), toggleFloat(window: Int, pid: Int32), create(Int), menu
}

@MainActor
final class WidgetBarView: NSView {
    struct Cell: Equatable {
        var text: String
        var spaceName: String?
        var symbol: String?
        var window: Window?
        var target: BarTarget
        var group: String
        var focus = false
        var visible = false
        var display: Int?
        var isProcess = false
        var tooltip: String
        var width: CGFloat = 0
        var opacity: CGFloat = 1
        var hiddenApps: [String] = []
        var marksTextTruncation = true
        var isFloatToggle: Bool {
            if case .toggleFloat = target { return true }
            return false
        }
        var currentSpace: Bool {
            if case .space = target { return focus || visible }
            return false
        }
        static func == (a: Self, b: Self) -> Bool {
            // Geometry is not visible unless it changes the order of the resulting cells.
            a.hasSameDrawing(as: b) && a.spaceName == b.spaceName && a.target == b.target
                && a.group == b.group && a.isProcess == b.isProcess && a.display == b.display
                && a.tooltip == b.tooltip && a.window?.focused == b.window?.focused && a.hiddenApps == b.hiddenApps
        }
        func hasSameDrawing(as other: Self) -> Bool {
            text == other.text && symbol == other.symbol
                && focus == other.focus && visible == other.visible && currentSpace == other.currentSpace
                && opacity == other.opacity && window?.id == other.window?.id && window?.pid == other.window?.pid
                && marksTextTruncation == other.marksTextTruncation
        }
    }
    struct RenderState: Equatable {
        let cells: [Cell]
        let settings: AppSettings
        let omitted: Int
        let height: CGFloat
        let verticalLimit: CGFloat?
        let enabled: Bool
    }
    struct Layout {
        let state: RenderState
        let cells: [Cell]
        let frames: [NSRect]
        let backgrounds: [(NSRect, Bool, Bool)]
        let separators: [CGFloat]
        let size: NSSize
        let regularFont: NSFont
        let boldFont: NSFont
    }
    private var renderedState: RenderState?
    private(set) var cells: [Cell] = []
    private var settings = AppSettings()
    private var backgrounds: [(NSRect, Bool, Bool)] = []
    private(set) var displaySeparators: [CGFloat] = []
    var onSelect: ((BarTarget) -> Void)?
    var contextMenu: ((BarTarget) -> NSMenu?)?
    override var intrinsicContentSize: NSSize { frame.size }

    func cell(at point: NSPoint) -> (target: BarTarget, frame: NSRect)? {
        guard let button = subviews.compactMap({ $0 as? WidgetButton }).first(where: { $0.frame.contains(point) }) else { return nil }
        return (button.cellInfo.target, button.frame)
    }

    func configure(_ snapshot: Snapshot, settings: AppSettings,
                   enabled: Bool = true, height: CGFloat = 24, display: Int? = nil,
                   verticalLimit: CGFloat? = nil, icon: (Window) -> NSImage?) {
        if let layout = prepare(snapshot, settings: settings, enabled: enabled, height: height, display: display, verticalLimit: verticalLimit) {
            apply(layout, icon: icon)
        }
    }

    // Prepare without touching the visible frame while the native slot catches up.
    func prepare(_ snapshot: Snapshot, settings: AppSettings,
                 enabled: Bool = true, height: CGFloat = 24, display: Int? = nil, verticalLimit: CGFloat? = nil) -> Layout? {
        let height = max(20, height)
        let iconSize = min(CGFloat(settings.iconSize), height - 4)
        let layoutSize = min(CGFloat(settings.layoutIconSize), height - 4)
        let content = WidgetContent(snapshot: snapshot, settings: settings, display: display)
        let widthBudget = verticalLimit == nil ? settings.width : Double(settings.floatingVerticalWidth)
        let limit = max(1, Int(widthBudget / 10))
        func bounded<T>(_ items: [T], count: Int? = nil, focused: (T) -> Bool) -> [T] {
            let priorities = Set(items.indices.filter { focused(items[$0]) })
            var indices = Set(items.indices.prefix(max(0, count ?? limit)))
            for index in priorities.sorted() where !indices.contains(index) {
                if let replace = indices.filter({ !priorities.contains($0) }).max() { indices.remove(replace) }
                indices.insert(index)
            }
            return indices.sorted().map { items[$0] }
        }
        func short(_ string: String, count: Int, suffix: String = "…") -> String {
            let clean = string.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return clean.count > count ? String(clean.prefix(count)) + suffix : clean
        }
        func layoutSymbol(_ layout: String) -> String {
            layout == "float" ? "macwindow.on.rectangle" : (layout == "stack" ? "square.stack.3d.up" : "rectangle.split.2x2")
        }
        func windowCell(_ window: Window, space: Space?, group: String, active: Bool = false, process: Bool = false) -> Cell {
            let style = process ? (settings.showLayout && window.focused ? settings.layoutStyle : .off) : settings.spaceWindowLayout
            var text = process && window.focused && !settings.processOnlyIcon ? short(window.app, count: 16) : ""
            if style == .text { text += (text.isEmpty ? "" : " ") + window.layout }
            if window.sticky { text += " ⌖" }
            if window.stackIndex != 0 { text += " \(window.stackIndex)" }
            let title = process && window.focused && settings.showWindowTitle && !settings.processOnlyIcon ? short(window.title, count: 20) : ""
            if !title.isEmpty { text += " " + title }
            return Cell(text: text,
                        symbol: style == .icon ? layoutSymbol(window.layout) : nil, window: window,
                        target: .window(window.id, space?.id), group: group,
                        focus: space == nil ? window.focused : active, visible: space?.visible ?? false, display: space?.display ?? window.display, isProcess: process,
                        tooltip: "\(window.app) — \(window.title) · \(window.state)\(window.stackIndex == 0 ? "" : " · Stack \(window.stackIndex)")",
                        opacity: window.focused ? 1 : CGFloat(settings.unfocusedBrightness) / 100)
        }
        var rows = [Cell]()
        var omitted = 0
        let rowLimit = verticalLimit.map { max(1, Int($0 / height)) }
        let groups = bounded(content.groups, count: rowLimit, focused: { $0.space.visible })
        omitted = content.groups.count - groups.count
        if verticalLimit != nil && omitted > 0 {
            let selected = Set(groups.map { $0.space.id })
            omitted += content.groups.lazy.filter { !selected.contains($0.space.id) }.reduce(0) { $0 + $1.windows.count }
        }
        var iconBudget = limit
        for group in groups {
            let space = group.space
            let label = short(space.label, count: verticalLimit == nil ? 12 : settings.floatingLabelLength,
                              suffix: verticalLimit == nil ? "…" : "")
            var name: String
            switch settings.spaceName {
            case .number: name = String(space.index)
            case .label: name = label.isEmpty ? String(space.index) : label
            case .numberAndLabel: name = label.isEmpty ? String(space.index) : "\(space.index): \(label)"
            }
            let spaceName = name
            if space.visible && settings.focusStyle == .brackets { name = "[\(name)]" }
            let id = "space-\(space.id)"
            let windows = bounded(group.windows, count: iconBudget, focused: \.focused)
            var labelCell = Cell(text: name, spaceName: spaceName, target: .space(space.id), group: id, focus: group.active,
                                 visible: space.visible, display: space.display,
                                 tooltip: "\(space.visible ? "Current Space" : "Space") \(space.index) · \(space.label) · Display \(space.display) · \(space.type). Right-click to manage.",
                                 marksTextTruncation: verticalLimit == nil)
            if verticalLimit == nil {
                iconBudget = max(0, iconBudget - windows.count)
                omitted += group.windows.count - windows.count
            } else if windows.count < group.windows.count {
                let candidates = Set(windows.map(\.id))
                labelCell.hiddenApps = group.windows.filter { !candidates.contains($0.id) }.map(\.app)
            }
            rows.append(labelCell)
            rows += windows.map { windowCell($0, space: space, group: id, active: group.active) }
        }
        let sticky = bounded(content.sticky, focused: \.focused)
        omitted += content.sticky.count - sticky.count
        rows += sticky.map { windowCell($0, space: nil, group: "sticky") }
        if settings.showCreateSpace, settings.spaceScope != .hidden, let space = content.activeSpace {
            rows.append(Cell(text: "+", target: .create(space.id), group: "create", tooltip: "Create a Space on Display \(space.display)"))
        }
        if settings.windowScope != .hidden {
            if settings.spaceLayout != .off, let space = content.activeSpace {
                rows.append(Cell(text: settings.spaceLayout == .text ? "Space \(space.type)" : "",
                                 symbol: settings.spaceLayout == .icon ? layoutSymbol(space.type) : nil,
                                 target: .menu, group: "layout", isProcess: true, tooltip: "Current Space layout: \(space.type)"))
            }
            let process = bounded(content.process, focused: \.focused)
            omitted += content.process.count - process.count
            rows += process.flatMap { window -> [Cell] in
                let group = "process-\(window.id)"
                var app = windowCell(window, space: nil, group: group, process: true)
                guard let symbol = app.symbol, window.focused,
                      display == nil || (window.display ?? snapshot.spaces.first { $0.index == window.space }?.display) == display
                else { return [app] }
                app.symbol = nil
                let action = window.floating ? "Tile focused window" : "Float focused window"
                return [app, Cell(text: "", symbol: symbol, target: .toggleFloat(window: window.id, pid: window.pid),
                                  group: group, focus: true, display: app.display, isProcess: true,
                                  tooltip: "\(action) · \(window.app)")]
            }
            if process.isEmpty {
                rows.append(Cell(text: settings.processOnlyIcon ? "" : "Desktop", symbol: "app.dashed", target: .menu, group: "desktop", isProcess: true, tooltip: "No windows in the selected Process scope"))
            }
        }
        let state = RenderState(cells: rows, settings: settings, omitted: omitted, height: height, verticalLimit: verticalLimit, enabled: enabled)
        guard state != renderedState else { return nil }
        var regularFont = font(settings: settings, height: height), boldFont = font(settings: settings, height: height, bold: true)
        func measure(_ cell: Cell) -> CGFloat {
            let label: CGFloat
            if let name = cell.spaceName {
                let marked = settings.focusStyle == .brackets ? "[\(name)]" : name
                label = max((name as NSString).size(withAttributes: [.font: regularFont]).width,
                            (marked as NSString).size(withAttributes: [.font: boldFont]).width)
            } else {
                label = (cell.text as NSString).size(withAttributes: [.font: cell.focus || cell.currentSpace ? boldFont : regularFont]).width
            }
            return ceil(label) + (cell.window == nil ? 0 : iconSize) + (cell.symbol == nil ? 0 : layoutSize + 1) + (cell.window == nil ? 6 : 2)
        }
        func overflow(_ count: Int) -> Cell {
            var cell = Cell(text: "+\(count)", target: .menu, group: "overflow", tooltip: "\(count) additional items · Open the full menu")
            cell.width = measure(cell)
            return cell
        }
        if let verticalLimit {
            return verticalLayout(state, maximumHeight: verticalLimit, regularFont: regularFont, boldFont: boldFont,
                                  measure: measure, overflow: overflow)
        }
        var groupGap = CGFloat(settings.groupSpacing), iconGap = CGFloat(settings.spaceIconGap)
        var displayGap = CGFloat(settings.displayGap)
        var showSeparators = settings.displaySeparatorStyle != .none
        let separatorGap = CGFloat(settings.displaySeparatorThickness) + CGFloat(settings.displaySeparatorPadding) * 2
        func separatorBoundary(_ a: Cell, _ b: Cell) -> Bool {
            (!a.isProcess && b.isProcess)
                || (a.group.hasPrefix("space-") && b.group.hasPrefix("space-") && a.display != nil && b.display != nil && a.display != b.display)
        }
        func gap(_ a: Cell, _ b: Cell) -> CGFloat {
            if a.group == b.group { return iconGap }
            if showSeparators && separatorBoundary(a, b) { return separatorGap }
            if let first = a.display, let second = b.display, first != second { return displayGap }
            return groupGap
        }
        func total(_ items: [Cell]) -> CGFloat {
            items.reduce(4) { $0 + $1.width } + zip(items, items.dropFirst()).reduce(0) { $0 + gap($1.0, $1.1) }
        }
        for index in rows.indices { rows[index].width = measure(rows[index]) }
        while total(rows + (omitted > 0 ? [overflow(omitted)] : [])) > settings.width {
            if let index = rows.lastIndex(where: { $0.window != nil && $0.window?.focused != true }) {
                rows.remove(at: index); omitted += 1
            } else if let index = rows.lastIndex(where: { if case .space = $0.target { return !$0.focus && !$0.visible }; return false }) {
                rows.remove(at: index); omitted += 1
            } else if let index = rows.firstIndex(where: { $0.group == "layout" }) {
                rows.remove(at: index)
            } else if let index = rows.firstIndex(where: { $0.window != nil && !$0.text.isEmpty }) {
                rows[index].text = ""; rows[index].width = measure(rows[index])
            } else if let index = rows.firstIndex(where: { cell in
                guard case .space(let id) = cell.target, let space = snapshot.spaces.first(where: { $0.id == id }) else { return false }
                let short = cell.currentSpace && settings.focusStyle == .brackets ? "[\(space.index)]" : String(space.index)
                return cell.text != short
            }), case .space(let id) = rows[index].target, let space = snapshot.spaces.first(where: { $0.id == id }) {
                rows[index].text = rows[index].currentSpace && settings.focusStyle == .brackets ? "[\(space.index)]" : String(space.index)
                rows[index].spaceName = String(space.index)
                rows[index].width = measure(rows[index])
            } else if showSeparators {
                showSeparators = false
            } else if groupGap > 2 || iconGap > 0 || displayGap > 2 {
                groupGap = min(groupGap, 2); iconGap = 0; displayGap = min(displayGap, 2)
            } else if rows.filter({ $0.window?.focused == true }).count > 1,
                      let index = rows.firstIndex(where: { !$0.isProcess && $0.window?.focused == true }) {
                rows.remove(at: index); omitted += 1
            } else if let index = rows.firstIndex(where: { $0.symbol != nil && !$0.isFloatToggle }) {
                rows[index].symbol = nil; rows[index].width = measure(rows[index])
            } else if let index = rows.firstIndex(where: \.isFloatToggle) {
                rows.remove(at: index)
            } else { break }
        }
        if omitted > 0 { rows.append(overflow(omitted)) }
        if rows.isEmpty {
            var fallback = Cell(text: "Yabai", target: .menu, group: "menu", tooltip: "Open all Spaces, windows and settings")
            fallback.width = measure(fallback); rows.append(fallback)
        }
        // Keep native-height icons clickable when large text exceeds a very narrow width.
        while total(rows) > settings.width && regularFont.pointSize > 8 {
            let maximum = max(8, regularFont.pointSize - 1)
            regularFont = font(settings: settings, height: height, maximumSize: maximum)
            boldFont = font(settings: settings, height: height, bold: true, maximumSize: maximum)
            for index in rows.indices { rows[index].width = measure(rows[index]) }
        }
        while total(rows) > settings.width {
            if let index = rows.indices.filter({ rows[$0].window == nil && rows[$0].symbol == nil && rows[$0].width > 12 })
                .max(by: { rows[$0].width < rows[$1].width }) {
                rows[index].width -= min(rows[index].width - 12, total(rows) - CGFloat(settings.width))
            } else if let index = rows.firstIndex(where: { if case .create = $0.target { return true }; return false }) {
                rows.remove(at: index)
            } else if let index = rows.lastIndex(where: { if case .space(let id) = $0.target { return id != content.activeSpace?.id }; return false }) {
                rows.remove(at: index); omitted += 1
                if let index = rows.firstIndex(where: { $0.group == "overflow" }) { rows[index] = overflow(omitted) }
                else { rows.append(overflow(omitted)) }
            } else if groupGap > 0 || displayGap > 0 || iconGap > 0 {
                groupGap = 0; displayGap = 0; iconGap = 0
            } else { break }
        }
        var frames = [NSRect](), backgrounds = [(NSRect, Bool, Bool)](), separators = [CGFloat]()
        var x: CGFloat = 2
        for (index, cell) in rows.enumerated() {
            let frame = NSRect(x: x, y: 1, width: cell.width, height: height - 2)
            frames.append(frame)
            if index > 0, rows[index - 1].group == cell.group, let last = backgrounds.popLast() {
                backgrounds.append((last.0.union(frame), last.1, last.2))
            } else { backgrounds.append((frame, cell.focus, cell.visible)) }
            x += cell.width
            if index + 1 < rows.count {
                let next = rows[index + 1], spacing = gap(cell, next)
                if showSeparators && separatorBoundary(cell, next) { separators.append(x + spacing / 2) }
                x += spacing
            }
        }
        return Layout(state: state, cells: rows, frames: frames, backgrounds: backgrounds, separators: separators,
                      size: NSSize(width: x + 2, height: height), regularFont: regularFont, boldFont: boldFont)
    }

    private func verticalLayout(_ state: RenderState, maximumHeight: CGFloat, regularFont: NSFont, boldFont: NSFont,
                                measure: (Cell) -> CGFloat, overflow: (Int) -> Cell) -> Layout {
        let settings = state.settings
        let width = CGFloat(settings.floatingVerticalWidth), innerWidth = width - 4
        let height = max(1, maximumHeight), edge = min(2, height / 4)
        let rowHeight = min(state.height, height - edge * 2)
        let gap = CGFloat(settings.groupSpacing)
        let sectionGap = settings.displaySeparatorStyle == .none
            ? CGFloat(settings.displayGap)
            : CGFloat(settings.displaySeparatorThickness) + CGFloat(settings.displaySeparatorPadding) * 2
        let minimumLabel: CGFloat = 16
        var marker = Cell(text: "…", target: .menu, group: "", tooltip: "")
        marker.width = min(measure(marker), innerWidth - minimumLabel)
        let iconGap = min(CGFloat(settings.spaceIconGap), max(0, innerWidth - minimumLabel - marker.width))
        var rows: [[Cell]] = [], footer: [Cell] = []
        var omitted = state.omitted
        for var cell in state.cells {
            cell.width = measure(cell)
            if case .space = cell.target { rows.append([cell]) }
            else if let last = rows.indices.last, rows[last][0].group == cell.group { rows[last].append(cell) }
            else if case .create = cell.target { footer.insert(cell, at: 0) }
            else { footer.append(cell) }
        }
        if rows.isEmpty && footer.isEmpty && omitted == 0 {
            let menu = Cell(text: "Yabai", target: .menu, group: "menu", tooltip: "Open all Spaces, windows and settings")
            footer = [menu]
            footer[0].width = measure(menu)
        }
        func widthOf(_ cells: [Cell]) -> CGFloat {
            cells.reduce(0) { $0 + $1.width } + CGFloat(max(0, cells.count - 1)) * iconGap
        }
        for index in rows.indices {
            var name = rows[index][0]
            var icons = Array(rows[index].dropFirst())
            var firstCharacter = name
            firstCharacter.spaceName = name.spaceName.map { String($0.prefix(1)) }
            let nameMinimum = min(measure(firstCharacter), innerWidth - marker.width - iconGap)
            let reserved = max(nameMinimum, min(name.width, innerWidth * 0.55))
            func trailingWidth() -> CGFloat {
                let cells = name.hiddenApps.isEmpty ? icons : icons + [marker]
                return cells.isEmpty ? 0 : widthOf(cells) + iconGap
            }
            func hideIcon(at index: Int) {
                if let window = icons.remove(at: index).window { name.hiddenApps.append(window.app) }
            }
            while !icons.isEmpty && trailingWidth() > innerWidth - reserved {
                if icons.count > 1, let index = icons.lastIndex(where: { $0.window?.focused != true }) {
                    hideIcon(at: index)
                } else if trailingWidth() <= innerWidth - nameMinimum {
                    break
                } else if let index = icons.lastIndex(where: { !$0.text.isEmpty || $0.symbol != nil }) {
                    icons[index].text = ""
                    icons[index].symbol = nil
                    icons[index].width = measure(icons[index])
                } else {
                    hideIcon(at: icons.count - 1)
                }
            }
            name.width = innerWidth - trailingWidth()
            if !name.hiddenApps.isEmpty {
                var overflow = marker
                overflow.group = name.group
                overflow.display = name.display
                let apps = Set(name.hiddenApps).sorted()
                let extra = apps.count > 8 ? ", +\(apps.count - 8) more" : ""
                overflow.tooltip = "\(name.hiddenApps.count) more app icons: \(apps.prefix(8).joined(separator: ", "))\(extra) · Click to open the full menu"
                icons.append(overflow)
            }
            rows[index] = [name] + icons
        }
        func rowGap(after row: [Cell], before next: [Cell]) -> (size: CGFloat, section: Bool) {
            let section = row[0].display != next[0].display || next[0].spaceName == nil
            return (section ? sectionGap : gap, section)
        }
        func barHeight() -> CGFloat {
            let footerVisible = !footer.isEmpty || omitted > 0
            let between = zip(rows, rows.dropFirst()).reduce(CGFloat.zero) {
                $0 + rowGap(after: $1.0, before: $1.1).size
            }
            let footerHeight = footerVisible ? rowHeight + (rows.isEmpty ? 0 : sectionGap) : 0
            return edge * 2 + CGFloat(rows.count) * rowHeight + between + footerHeight
        }
        while barHeight() > height, !rows.isEmpty {
            let index = rows.lastIndex { !$0[0].visible && !$0[0].focus }
                ?? rows.lastIndex { !$0[0].focus } ?? rows.count - 1
            let removed = rows.remove(at: index)
            omitted += 1 + removed[0].hiddenApps.count + removed.dropFirst().filter { $0.window != nil }.count
        }
        while widthOf(footer + (omitted > 0 ? [overflow(omitted)] : [])) > innerWidth, !footer.isEmpty {
            let floatToggle = footer.firstIndex(where: \.isFloatToggle)
            let index = footer.lastIndex { cell in
                if case .create = cell.target { return false }
                return !cell.isFloatToggle && (cell.window?.focused != true || !cell.text.isEmpty)
            } ?? floatToggle ?? footer.count - 1
            if footer[index].window != nil, !footer[index].text.isEmpty {
                footer[index].text = ""
                footer[index].width = measure(footer[index])
            } else {
                let removed = footer.remove(at: index)
                if !removed.isFloatToggle && (floatToggle == nil || removed.group != "layout") { omitted += 1 }
            }
        }
        if omitted > 0 {
            var item = overflow(omitted)
            item.width = min(item.width, innerWidth)
            footer.append(item)
        }
        let size = NSSize(width: width, height: barHeight())
        if !footer.isEmpty { rows.append(footer) }
        var y = size.height - edge - rowHeight
        var cells: [Cell] = [], frames: [NSRect] = [], backgrounds: [(NSRect, Bool, Bool)] = [], separators: [CGFloat] = []
        for (index, row) in rows.enumerated() {
            var x: CGFloat = 2
            for (column, cell) in row.enumerated() {
                let frame = NSRect(x: x, y: y, width: cell.width, height: rowHeight)
                frames.append(frame)
                cells.append(cell)
                if row[0].spaceName == nil {
                    if column > 0, row[column - 1].group == cell.group, let last = backgrounds.popLast() {
                        backgrounds.append((last.0.union(frame), last.1, last.2))
                    } else { backgrounds.append((frame, cell.focus, cell.visible)) }
                }
                x += cell.width + iconGap
            }
            if row[0].spaceName != nil {
                backgrounds.append((NSRect(x: 2, y: y, width: innerWidth, height: rowHeight), row[0].focus, row[0].visible))
            }
            if index + 1 < rows.count {
                let spacing = rowGap(after: row, before: rows[index + 1])
                if spacing.section && settings.displaySeparatorStyle != .none { separators.append(y - spacing.size / 2) }
                y -= spacing.size + rowHeight
            }
        }
        return Layout(state: state, cells: cells, frames: frames, backgrounds: backgrounds, separators: separators,
                      size: size, regularFont: regularFont, boldFont: boldFont)
    }

    func apply(_ layout: Layout, icon: (Window) -> NSImage?) {
        let settings = layout.state.settings, height = layout.state.height
        let nameColumnWidth = layout.state.verticalLimit != nil && settings.floatingLabelAlignment != .left
            ? zip(layout.cells, layout.frames).compactMap { $0.0.spaceName == nil ? nil : $0.1.width }.min()
            : nil
        let appearanceChanged = self.settings != settings
        let monochromeChanged = self.settings.monochrome != settings.monochrome
        let oldBackgrounds = backgrounds, oldSeparators = displaySeparators
        var buttons = subviews.compactMap { $0 as? WidgetButton }
        // Reuse buttons by position: clicks read cellInfo at action time, and icons reload only
        // when a slot's PID changes. A button AppKit is still tracking keeps its old target, so
        // that rare case rebuilds instead of retargeting the pressed view.
        if buttons.contains(where: { $0.isTracking || $0.isHighlighted }) {
            subviews.forEach { $0.removeFromSuperview() }
            buttons = []
        }
        for extra in buttons.dropFirst(layout.cells.count) { extra.removeFromSuperview() }
        buttons = Array(buttons.prefix(layout.cells.count))
        let reuse = buttons.count == layout.cells.count
        self.settings = settings
        renderedState = layout.state
        cells = layout.cells
        backgrounds = layout.backgrounds
        displaySeparators = layout.separators
        for (index, cell) in cells.enumerated() {
            let reused = index < buttons.count
            let button = reused ? buttons[index] : WidgetButton(frame: layout.frames[index])
            let previous = button.cellInfo
            let textFont = cell.focus || cell.currentSpace ? layout.boldFont : layout.regularFont
            let nameAlignment = layout.state.verticalLimit != nil && cell.spaceName != nil ? settings.floatingLabelAlignment : .left
            let nameWidth = cell.spaceName == nil ? nil : nameColumnWidth
            let enabled = layout.state.enabled || cell.target == .menu
            let redraw = !reused || appearanceChanged || previous?.hasSameDrawing(as: cell) != true
                || button.frame != layout.frames[index] || button.textFont != textFont
                || button.isEnabled != enabled || button.nameAlignment != nameAlignment || button.nameColumnWidth != nameWidth
            button.cellInfo = cell
            if redraw {
                if button.frame != layout.frames[index] { button.frame = layout.frames[index] }
                button.textFont = textFont
                button.nameAlignment = nameAlignment
                button.nameColumnWidth = nameWidth
                button.iconSize = min(CGFloat(settings.iconSize), height - 4)
                button.layoutSize = min(CGFloat(settings.layoutIconSize), height - 4)
                if !reused || monochromeChanged || previous?.window?.pid != cell.window?.pid {
                    button.appIcon = cell.window.flatMap(icon)
                }
                if !reused || previous?.symbol != cell.symbol {
                    button.stateIcon = cell.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: cell.tooltip) }
                }
                button.underline = cell.currentSpace && settings.focusStyle == .underline
                button.textColor = settings.contentColor
                button.symbolColor = settings.contentColor
                if case .space = cell.target { button.textColor = settings.spaceNameColor(focused: cell.focus, visible: cell.visible) }
                if button.isEnabled != enabled { button.isEnabled = enabled }
                button.needsDisplay = true
            }
            if !reused {
                button.owner = self
                button.tag = index
                button.target = self
                button.action = #selector(selected(_:))
                button.isBordered = false
            }
            let tooltip = cell.tooltip + " · Right-click for menu and settings"
            if button.toolTip != tooltip {
                button.toolTip = tooltip
                button.setAccessibilityLabel(tooltip)
            }
            if !reused { addSubview(button) }
        }
        let resized = frame.size != layout.size
        if resized {
            setFrameSize(layout.size)
            invalidateIntrinsicContentSize()
        }
        if !reuse || appearanceChanged || resized || oldSeparators != displaySeparators || oldBackgrounds.count != backgrounds.count {
            needsDisplay = true
        } else {
            for (old, new) in zip(oldBackgrounds, backgrounds) where old.0 != new.0 || old.1 != new.1 || old.2 != new.2 {
                setNeedsDisplay(old.0.union(new.0))
            }
        }
    }

    private func font(settings: AppSettings, height: CGFloat, bold: Bool = false, maximumSize: CGFloat = .greatestFiniteMagnitude) -> NSFont {
        let size = min(CGFloat(settings.fontSize), height - 6, maximumSize)
        var base = NSFont(name: settings.fontName, size: size) ?? NSFont.systemFont(ofSize: size)
        let lineHeight = base.ascender - base.descender + base.leading
        if lineHeight > height - 4 { base = NSFontManager.shared.convert(base, toSize: size * (height - 4) / lineHeight) }
        return bold ? NSFontManager.shared.convert(base, toHaveTrait: .boldFontMask) : base
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        for (rect, focused, visible) in backgrounds {
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: CGFloat(settings.cornerRadius), yRadius: CGFloat(settings.cornerRadius))
            settings.spaceColor(focused: focused, visible: visible).withAlphaComponent(settings.backgroundAlpha(focused: focused, visible: visible)).setFill()
            path.fill()
            if settings.showBorder && settings.backgroundAlpha(focused: focused, visible: visible) > 0 { NSColor.labelColor.withAlphaComponent(0.15).setStroke(); path.lineWidth = 1; path.stroke() }
        }
        let separatorColor = settings.separatorColor.withAlphaComponent(0.45)
        separatorColor.setStroke()
        for position in displaySeparators {
            let line = NSBezierPath()
            if renderedState?.verticalLimit != nil {
                line.move(to: NSPoint(x: 3, y: position))
                line.line(to: NSPoint(x: bounds.width - 3, y: position))
            } else {
                line.move(to: NSPoint(x: position, y: bounds.height * 0.25))
                line.line(to: NSPoint(x: position, y: bounds.height * 0.75))
            }
            line.lineWidth = CGFloat(settings.displaySeparatorThickness)
            line.stroke()
        }
    }
    @objc private func selected(_ sender: NSButton) {
        // A refresh can replace the visible list while AppKit is still tracking this button.
        if let target = (sender as? WidgetButton)?.cellInfo.target { onSelect?(target) }
    }
}

@MainActor
private final class WidgetButton: NSButton {
    weak var owner: WidgetBarView?
    override var isFlipped: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var needsPanelToBecomeKey: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    var cellInfo: WidgetBarView.Cell!
    var appIcon: NSImage?
    var stateIcon: NSImage?
    var textFont = NSFont.systemFont(ofSize: 11)
    var nameAlignment: AppSettings.NameAlignment = .left
    var nameColumnWidth: CGFloat?
    var textColor = NSColor.labelColor
    var symbolColor = NSColor.labelColor
    var iconSize: CGFloat = 16
    var layoutSize: CGFloat = 16
    var underline = false
    // NSButton runs its own tracking loop inside mouseDown; refreshes can still land during it,
    // including after the pointer leaves and the highlight turns off.
    private(set) var isTracking = false
    override func mouseDown(with event: NSEvent) {
        isTracking = true
        defer { isTracking = false }
        super.mouseDown(with: event)
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let target = cellInfo?.target else { return super.menu(for: event) }
        return owner?.contextMenu?(target) ?? super.menu(for: event)
    }
    override func resetCursorRects() { if isEnabled { addCursorRect(bounds, cursor: .pointingHand) } }
    override func draw(_ dirtyRect: NSRect) {
        guard let cell = cellInfo else { return }
        if isHighlighted { NSColor.selectedContentBackgroundColor.withAlphaComponent(0.35).setFill(); NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill() }
        let opacity = isEnabled ? cell.opacity : 0.5
        var x: CGFloat = cell.window == nil ? 3 : 1
        if cell.window != nil {
            if let appIcon { drawIcon(appIcon, in: NSRect(x: x, y: (bounds.height - iconSize) / 2, width: iconSize, height: iconSize), opacity: opacity) }
            x += iconSize
        }
        if let stateIcon {
            let symbol = stateIcon.withSymbolConfiguration(.init(pointSize: layoutSize, weight: .medium)) ?? stateIcon
            drawIcon(symbol, in: NSRect(x: x, y: (bounds.height - layoutSize) / 2, width: layoutSize, height: layoutSize), opacity: opacity)
            x += layoutSize + 1
        }
        let availableWidth = max(0, (nameColumnWidth ?? bounds.width) - x - 1)
        guard !cell.text.isEmpty, availableWidth > 0, let context = NSGraphicsContext.current?.cgContext else { return }
        let color = (isEnabled ? textColor : .disabledControlTextColor).withAlphaComponent(opacity)
        let attributes: [NSAttributedString.Key: Any] = [.font: textFont, NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor]
        var line = CTLineCreateWithAttributedString(NSAttributedString(string: cell.text, attributes: attributes))
        var textWidth = CTLineGetTypographicBounds(line, nil, nil, nil)
        if textWidth > availableWidth {
            let ellipsis = cell.marksTextTruncation
                ? CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attributes)) : nil
            guard let truncated = CTLineCreateTruncatedLine(line, availableWidth, .end, ellipsis) else { return }
            line = truncated
            textWidth = min(CTLineGetTypographicBounds(line, nil, nil, nil), availableWidth)
        }
        let imageBounds = CTLineGetImageBounds(line, nil)
        let glyphBounds = imageBounds.isNull || imageBounds.isEmpty
            ? CTLineGetBoundsWithOptions(line, .excludeTypographicLeading) : imageBounds
        let textX: CGFloat
        switch nameAlignment {
        case .left: textX = x
        case .center: textX = x + (availableWidth - textWidth) / 2
        case .right: textX = x + availableWidth - textWidth
        }
        // Center visible glyphs like app icons, excluding font padding and the focus underline.
        let baseline = bounds.midY - glyphBounds.midY
        context.saveGState()
        context.clip(to: NSRect(x: x, y: 0, width: availableWidth, height: bounds.height))
        context.textMatrix = .identity
        context.textPosition = NSPoint(x: textX, y: baseline)
        CTLineDraw(line, context)
        context.restoreGState()
        if underline {
            let y = max(1, floor(baseline + glyphBounds.minY - 4))
            color.setFill()
            NSBezierPath(roundedRect: NSRect(x: textX, y: y, width: textWidth, height: 2), xRadius: 1, yRadius: 1).fill()
        }
    }

    private func drawIcon(_ image: NSImage, in rect: NSRect, opacity: CGFloat) {
        let rendered: NSImage
        if image.isTemplate {
            rendered = NSImage(size: rect.size, flipped: false) { bounds in
                image.draw(in: bounds)
                self.symbolColor.setFill()
                bounds.fill(using: .sourceAtop)
                return true
            }
        } else { rendered = image }
        rendered.draw(in: rect, from: .zero, operation: .sourceOver, fraction: opacity)
    }
}
