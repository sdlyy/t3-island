import AppKit
import Combine
import SwiftUI

/// Owns the islands, one per display the settings pick: places each at the settings' spot (over the notch,
/// along the menu bar, or on a side edge), moves it when dragged, and makes them click-through everywhere
/// except the island itself.
@MainActor
final class IslandController: NSObject {
    private let store: Store
    private let settings: SettingsStore
    private let settingsWindow = SettingsWindow()
    private var islands: [CGDirectDisplayID: Island] = [:]
    private var monitors: [Any] = []
    private var placementChange: AnyCancellable?

    /// Wide enough for the expanded island plus its shadow; the transparent rest ignores the mouse.
    private static let panelWidth = IslandView.expandedWidth + 80
    /// Kept clear above the Dock or the bottom of the screen; the island scrolls rather than reach it.
    private static let bottomMargin: CGFloat = 12
    /// Kept clear below the menu bar and above the Dock on a side edge.
    private static let sideMargin: CGFloat = 8

    init(store: Store, settings: SettingsStore) {
        self.store = store
        self.settings = settings
        super.init()

        placeIslands(on: settings.value.display, at: settings.value.placement)
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil
        )
        // @Published sends the new value before it's stored, so it's passed along rather than read back.
        placementChange = settings.$value.map { ($0.display, $0.placement) }.removeDuplicates { $0 == $1 }.dropFirst()
            .sink { [weak self] display, placement in self?.placeIslands(on: display, at: placement) }
        installMouseMonitors()
    }

    // MARK: Placement

    @objc private func screensChanged() { placeIslands(on: settings.value.display, at: settings.value.placement) }

    private func placeIslands(on display: IslandDisplay, at placement: IslandPlacement) {
        let screens = display.screens()
        let ids = Set(screens.map(\.displayID))
        for (id, island) in islands where !ids.contains(id) {
            island.cancelPending()
            island.panel.orderOut(nil)
            islands[id] = nil
        }
        for screen in screens {
            let island = islands[screen.displayID] ?? makeIsland()
            islands[screen.displayID] = island
            place(island, on: screen, at: placement)
            island.panel.orderFrontRegardless()
        }
        store.wantsLines = islands.values.contains { $0.state.expanded }
    }

    private func makeIsland() -> Island {
        let island = Island()
        let root = IslandView(
            store: store,
            state: island.state,
            onToggle: { [weak self, weak island] in
                guard let self, let island else { return }
                setExpanded(island, !island.state.expanded)
            },
            onOpen: { [weak self, weak island] thread in
                guard let self, let island else { return }
                store.open(thread)
                setExpanded(island, false)
            },
            onSettings: { [weak self, weak island] in
                guard let self, let island else { return }
                setExpanded(island, false)
                settingsWindow.show(settings: settings, store: store, on: island.panel.screen)
            },
            onMove: { [weak self, weak island] ended in
                guard let self, let island else { return }
                move(island, ended: ended)
            }
        )
        let host = IslandHostingView(rootView: root.environmentObject(settings))
        host.sizingOptions = []
        island.panel.contentView = host
        return island
    }

    private func place(_ island: Island, on screen: NSScreen, at placement: IslandPlacement) {
        island.screen = screen
        let state = island.state
        let frame = screen.frame, visible = screen.visibleFrame
        let width = Self.panelWidth
        let panel: NSRect

        switch placement.edge {
        case .top:
            var centre = frame.minX + frame.width * placement.position
            if screen.safeAreaInsets.top > 0,
               let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
                let notchWidth = frame.width - left.width - right.width
                let notchCentre = frame.minX + left.width + notchWidth / 2
                // Anything that would reach under the notch goes around it instead, since the notch hides it.
                let halfIsland = (state.menuBarWidth > 0 ? state.menuBarWidth : 120) / 2
                let overNotch = abs(centre - notchCentre) < notchWidth / 2 + halfIsland
                if overNotch { centre = notchCentre }
                state.notch = NotchMetrics(width: overNotch ? notchWidth : 0, height: screen.safeAreaInsets.top,
                                           hasNotch: overNotch)
            } else {
                let menuBar = frame.maxY - visible.maxY
                state.notch = NotchMetrics(
                    width: 0,
                    height: menuBar >= 20 ? menuBar : NSStatusBar.system.thickness,
                    hasNotch: false
                )
            }
            // The panel reaches down to the usable area's bottom, which caps how tall the expanded island grows,
            // and stays on screen near a corner; the island inside it then sits off its centre.
            let height = frame.maxY - visible.minY - Self.bottomMargin
            let x = min(max(centre - width / 2, frame.minX), frame.maxX - width)
            panel = NSRect(x: x, y: frame.maxY - height, width: width, height: height)
            state.along = centre - x
        case .left, .right:
            let height = visible.height - 2 * Self.sideMargin
            let x = placement.edge == .left ? visible.minX : visible.maxX - width
            panel = NSRect(x: x, y: visible.minY + Self.sideMargin, width: width, height: height)
            state.along = visible.height * placement.position - Self.sideMargin
            state.notch = NotchMetrics(width: 0, height: NSStatusBar.system.thickness, hasNotch: false)
        }
        state.edge = placement.edge
        island.panel.setFrame(panel, display: true)
    }

    // MARK: Moving

    /// Follows the pointer while the compact island is dragged: the island sticks to the nearest edge
    /// (the menu bar, or the left or right side) and slides along it. Dropping it saves the spot for every display.
    private func move(_ island: Island, ended: Bool) {
        guard let screen = island.screen else { return }
        let frame = screen.frame, visible = screen.visibleFrame
        let mouse = NSEvent.mouseLocation
        let point = CGPoint(x: min(max(mouse.x, frame.minX), frame.maxX), y: min(max(mouse.y, frame.minY), frame.maxY))
        let state = island.state

        if island.drag == nil {
            island.cancelPending()
            // Keep the spot where it was grabbed under the pointer, rather than jump its centre there.
            let shape = screenRect(of: island)
            island.drag = Island.Drag(
                edge: state.edge,
                offset: state.edge == .top ? point.x - shape.midX : point.y - shape.midY
            )
        }
        guard let drag = island.drag else { return }

        let distances: [(IslandEdge, CGFloat)] = [
            (.top, frame.maxY - point.y), (.left, point.x - frame.minX), (.right, frame.maxX - point.x),
        ]
        let edge = distances.min { $0.1 < $1.1 }?.0 ?? .top
        let offset = edge == drag.edge ? drag.offset : 0
        let position = edge == .top
            ? (point.x - offset - frame.minX) / frame.width
            : (visible.maxY - (point.y - offset)) / visible.height
        let placement = IslandPlacement(edge: edge, position: min(max(position, 0), 1))

        if ended {
            island.drag = nil
            settings.value.placement = placement
        } else {
            place(island, on: screen, at: placement)
        }
    }

    /// The island's outline in screen coordinates.
    private func screenRect(of island: Island) -> CGRect {
        let shape = island.state.shapeFrame, frame = island.panel.frame
        return CGRect(x: frame.minX + shape.minX, y: frame.maxY - shape.maxY, width: shape.width, height: shape.height)
    }

    // MARK: Mouse

    private func installMouseMonitors() {
        let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: moves, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.trackMouse() }
        }) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: moves, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.trackMouse() }
            return event
        }) { monitors.append(local) }
        // Clicks in other apps close the expanded island.
        if let outside = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.collapseAll() }
        }) { monitors.append(outside) }
    }

    private func trackMouse() {
        for island in islands.values { trackMouse(island) }
    }

    private func collapseAll() {
        for island in islands.values { setExpanded(island, false) }
    }

    private func trackMouse(_ island: Island) {
        let state = island.state, panel = island.panel
        // While dragged, the island keeps the mouse and stays as it is.
        guard state.shapeFrame.size != .zero, island.drag == nil else { return }
        let slop: CGFloat = state.expanded ? 12 : 4
        let inside = screenRect(of: island).insetBy(dx: -slop, dy: -slop).contains(NSEvent.mouseLocation)

        if panel.ignoresMouseEvents == inside { panel.ignoresMouseEvents = !inside }
        if state.hovering != inside {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) { state.hovering = inside }
        }

        if state.expanded && !inside {
            if island.collapseWork == nil {
                island.collapseWork = after(0.4) { [weak self, weak island] in
                    if let island { self?.setExpanded(island, false) }
                }
            }
        } else {
            island.collapseWork?.cancel()
            island.collapseWork = nil
        }

        if !state.expanded && inside && settings.value.openOnHover {
            if island.openWork == nil {
                island.openWork = after(0.3) { [weak self, weak island] in
                    if let island { self?.setExpanded(island, true) }
                }
            }
        } else {
            island.openWork?.cancel()
            island.openWork = nil
        }
    }

    private func after(_ seconds: Double, _ action: @escaping () -> Void) -> DispatchWorkItem {
        let work = DispatchWorkItem(block: action)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
        return work
    }

    /// Opening one island closes the others, so only one dropdown is open at a time.
    private func setExpanded(_ island: Island, _ expanded: Bool) {
        island.cancelPending()
        guard island.state.expanded != expanded else { return }
        if expanded {
            for other in islands.values where other !== island { setExpanded(other, false) }
        }
        store.wantsLines = expanded
        if expanded { store.refresh() }
        withAnimation(.spring(response: 0.42, dampingFraction: expanded ? 0.78 : 0.88)) {
            island.state.expanded = expanded
        }
    }
}

/// The island on one display, with its own hover and open state.
@MainActor
private final class Island {
    let state = IslandState()
    let panel = IslandPanel()
    var screen: NSScreen?
    /// Set while the island is dragged: the edge it started on, and how far along it the pointer was from its centre.
    var drag: Drag?
    var collapseWork: DispatchWorkItem?

    struct Drag {
        let edge: IslandEdge
        let offset: CGFloat
    }
    var openWork: DispatchWorkItem?

    func cancelPending() {
        collapseWork?.cancel()
        collapseWork = nil
        openWork?.cancel()
        openWork = nil
    }
}

final class IslandPanel: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        isMovable = false
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    /// Borderless windows may sit over the menu bar; don't let AppKit push it down.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

final class IslandHostingView<Content: View>: NSHostingView<Content> {
    /// The panel never becomes key, so the first click must already act.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
