import AppKit
import Combine
import UniformTypeIdentifiers
import Carbon.HIToolbox
import KeycapKit

/// The orchestrator. Reconciles the stored tabs against the live display set
/// into on-screen tab windows, owns the shared drawer, and routes every
/// interaction (click, hover, drag-to-reposition, drop, hotkey, launch).
final class TabController {

    private let store: TabStore
    private let preferences: Preferences
    private let registry: DisplayRegistry
    private let drawer: DrawerWindowController
    private let clipboardHistory: ClipboardHistoryStore
    private lazy var clipboardMonitor = ClipboardMonitor(history: clipboardHistory)
    private let previewController = ItemPreviewController()
    private let folderBrowser = FolderBrowserController()
    private var previewIsOpen = false

    /// Presents the generated-icon editor (built lazily on first use).
    private lazy var iconEditor = IconEditorWindowController()
    /// Identifies the editor allowed to mutate/reopen its originating drawer. A newer
    /// editor invalidates callbacks from the window it replaces.
    private var iconEditorSessionID: UUID?

    private var tabWindows: [UUID: TabWindowController] = [:]
    /// Live per-tab hotkey registrations. The token is the registrar's opaque handle to
    /// the underlying Carbon hotkey; the spec is retained for conflict detection.
    private var hotkeys: [UUID: (token: HotkeyToken, spec: HotkeySpec)] = [:]
    /// The global-hotkey seam (LP-13), injected like `trashService`. Keycap's Carbon
    /// registrar on macOS; owns the platform hotkey objects and the id counter that used
    /// to live here as `hotkeyCounter`.
    private let hotkeyRegistrar: GlobalHotkeyRegistering
    /// Specs Carbon already refused to register this session (typically one another
    /// app owns; reserved combos are refused before Carbon is asked). Cached so a reconcile doesn't re-attempt — and re-log
    /// — the same external failure on every store mutation. Conflicts with another
    /// Top Drawer tab are detected before calling Carbon and are never cached here.
    private var failedHotkeySpecs: [UUID: HotkeySpec] = [:]
    private var openTabID: UUID?
    /// A new identity for every successful `openDrawer` call. It distinguishes a
    /// reopened drawer from the previous session even when the tab id is unchanged.
    private var drawerSessionID: UUID?
    /// Only the newest launch request in the current drawer session may apply its
    /// completion; a second launch supersedes the first.
    private var activeLaunchRequestID: UUID?
    /// Advances on each successful drawer open and each real drawer close. Toggle
    /// requests flow through those paths, so a snapshot detects intervening drawer
    /// activity even when the drawer ends up closed again.
    private var drawerInteractionGeneration: UInt = 0
    /// The app the user was last in during the current drawer session, so closing the
    /// drawer can return the keyboard to it if a prompt or pop-up activated Top Drawer:
    /// the frontmost app when the session began, then any other app activated while
    /// the drawer stayed open (see `startMonitoring`).
    private var handBackApp: NSRunningApplication?

    /// Who gets the keyboard once a drawer closes.
    private enum FocusAfterClose {
        /// The app the user was last in while the drawer was open, if Top Drawer has
        /// since become active (a prompt over the drawer, or a click in the folder
        /// pop-up or a preview, activates it).
        case previousApp
        /// Leave activation alone: a click in another app or a launch is already
        /// moving focus, or one of our own windows is about to take it.
        case unchanged
    }

    private var globalClickMonitor: Any?
    private var localKeyMonitor: Any?
    private var appActivationObserver: NSObjectProtocol?
    private var pendingHoverClose: DispatchWorkItem?
    private var pendingSpringOpen: DispatchWorkItem?
    private var pendingSpringOpenTabID: UUID?
    private var undoToastClearItem: DispatchWorkItem?
    private var cancellables = Set<AnyCancellable>()

    /// Observers for volume mount/unmount/rename, so an open Disks/Network drawer
    /// reflects the live set of mounted volumes. Torn down in `saveAndTeardown`.
    private var volumeObservers: [NSObjectProtocol] = []

    /// Live-refresh watch on the open folder tab's directory (FSEvents via a
    /// `DispatchSource`); `nil` when no folder drawer is open.
    private var folderWatch: DispatchSourceFileSystemObject?
    private var folderWatchPath: String?
    /// Watches the home Trash so the Trash item's icon (full/empty) and count badge
    /// update live when Finder empties it. Lives for the controller's lifetime.
    private var trashWatch: DispatchSourceFileSystemObject?
    private var pendingFolderRefresh: DispatchWorkItem?
    /// Coalesces bursts of Trash directory events into one icon refresh.
    private var pendingTrashRefresh: DispatchWorkItem?
    /// A light repeating scan that lights the Fresh tab pill's "just landed" dot;
    /// runs only while a Fresh tab exists.
    private var freshBadgeTimer: Timer?
    /// How recently a Fresh item must have arrived to light the pill dot.
    private static let freshRecentWindow: TimeInterval = 20 * 60

    /// One-shot Spotlight lookup backing the open **Fresh** tab and the **system**
    /// source of a Recents tab; cancelled when the drawer closes or another tab opens.
    private let spotlight = SpotlightQuery()
    private let freshScan = BackgroundListing<(hits: [RecentFileHit], items: [DrawerItem])>()
    private struct SpotlightWatchKey: Equatable {
        enum Configuration: Equatable {
            case fresh(directScan: Bool)
            case recents(RecentsSource)
        }

        let tabID: UUID
        let configuration: Configuration

        /// `preferences` folds the app-global direct-scan opt-in into a Fresh tab's
        /// key, so toggling it counts as different work and restarts the lookup.
        init?(tab: Tab, preferences: Preferences) {
            tabID = tab.id
            switch tab.kind {
            case .fresh:
                configuration = .fresh(directScan: preferences.freshDirectScan)
            case .recents where tab.recentsSource.includesSystem:
                configuration = .recents(tab.recentsSource)
            default:
                return nil
            }
        }
    }
    /// The complete work represented by `spotlight`, retained after its one-shot
    /// completion so unrelated reconciles do not issue the same lookup again.
    private var spotlightWatchKey: SpotlightWatchKey?
    private enum SpotlightWatchResult {
        case fresh([DrawerItem])
        case recents([RecentItem])
    }
    /// Completed source-stable results are kept with their full work key because a
    /// synchronous drawer refresh replaces system Recents with its local-only listing.
    private var completedSpotlightResult: (key: SpotlightWatchKey, result: SpotlightWatchResult)?
    /// A dedicated Spotlight lookup for the Fresh pill dot, so the badge never
    /// competes with (or restarts) the open drawer's query.
    private let freshBadgeSpotlight = SpotlightQuery()
    /// The per-source "did something just land" answers behind the Fresh pill dot:
    /// Spotlight's, and — with the direct-scan opt-in — the filesystem's. The dot
    /// shows their union (`applyFreshBadges`), so a broken Spotlight can't hold it
    /// dark, and a file each source saw must age out before the dot fades.
    private var freshBadgeSpotlightRecent = false
    private var freshBadgeScannedRecent = false

    /// Observers for app launch/terminate, so application items show a live "running"
    /// dot. Torn down in `saveAndTeardown`.
    private var runningAppObservers: [NSObjectProtocol] = []

    /// Edge-hover monitors (no permission needed — mouse only) that drive
    /// Dock-style auto-hide / auto-fade reveal. Active only while a concealable tab
    /// is shown and no drawer is open. See `refreshConcealment`.
    private var revealMonitorGlobal: Any?
    private var revealMonitorLocal: Any?
    /// Per-tab delayed re-conceal work, so a tab doesn't snap shut the instant the
    /// cursor leaves its reveal zone.
    private var pendingReConceal: [UUID: DispatchWorkItem] = [:]
    /// The tab currently being dragged, excluded from concealment so it can't slide
    /// out from under the cursor mid-drag.
    private var draggingTabID: UUID?
    /// The drag pasteboard's `changeCount` stamped at the latest observed mouse-down.
    /// A drag only counts as a *file* drag when the count has advanced past this —
    /// the pasteboard retains the previous drag's files, so content alone would
    /// false-positive the peek on every plain window drag / text selection.
    private var dragPasteboardCountAtPress = NSPasteboard(name: .drag).changeCount
    /// Cached "does the drag pasteboard hold file URLs" answer for a given
    /// `changeCount`, so the out-of-process read runs once per drag session rather
    /// than once per mouse-moved event.
    private var dragPasteboardCanReadFiles: (count: Int, canRead: Bool)?
    /// The guide the dragged tab is currently magnetized to, so the alignment haptic
    /// fires once per snap rather than every mouse-move while snapped.
    private var lastSnapGuide: Double?
    /// The pill's along-edge length captured at drag start, kept constant while
    /// previewing snaps to different edges.
    private var dragLength: CGFloat = 60
    /// Whether the tab currently being dragged is locked (won't move).
    private var dragLocked = false
    /// The Trash backend (metadata reads + recoverable move-to-Trash + Empty Trash),
    /// behind the platform-neutral `TrashServicing` seam. Injected (defaulting to the
    /// macOS backend) so the drop-on-Trash and Empty-Trash flows can be faked in tests
    /// and a Linux controller can supply its own. See PLAN.md §LP-12.
    private let trashService: TrashServicing

    /// Invoked to open Settings for a tab (the tab's context menu or the drawer's
    /// gear). `nil` opens Settings without selecting a tab. Wired by `AppDelegate`.
    var onOpenSettings: ((UUID?) -> Void)?

    init(store: TabStore, preferences: Preferences, registry: DisplayRegistry,
         trashService: TrashServicing = SystemTrashService(),
         hotkeyRegistrar: GlobalHotkeyRegistering = CarbonHotkeyRegistrar(signature: 0x4D44_5248)) {
        self.store = store
        self.preferences = preferences
        self.clipboardHistory = ClipboardHistoryStore(
            retention: preferences.persistClipboardHistory ? .acrossRestarts : .sessionOnly)
        self.registry = registry
        self.trashService = trashService
        self.hotkeyRegistrar = hotkeyRegistrar
        self.drawer = DrawerWindowController(preferences: preferences)

        wireDrawer()
        clipboardHistory.$entries
            .sink { [weak self] entries in self?.drawer.model.clipboardEntries = entries }
            .store(in: &cancellables)
        clipboardHistory.$persistenceError
            .sink { [weak self] error in self?.drawer.model.clipboardPersistenceError = error }
            .store(in: &cancellables)
        // Layout-save health reaches the same header as the clipboard's — a failing
        // save must be visible where the edits happen, not only in Settings.
        store.$persistenceError
            .sink { [weak self] error in self?.drawer.model.persistenceError = error }
            .store(in: &cancellables)
        // Apply the value synchronously so disabling retention immediately deletes it,
        // even if quit arrives before the general preference reconcile is delivered.
        preferences.$persistClipboardHistory.removeDuplicates()
            .sink { [weak self] persist in
                self?.clipboardHistory.setRetention(persist ? .acrossRestarts : .sessionOnly)
            }
            .store(in: &cancellables)
        startVolumeMonitoring()
        startRunningAppMonitoring()
        startTrashWatch()
        store.onChange = { [weak self] in self?.reconcile() }
        registry.onChange = { [weak self] in self?.reconcile() }
        // An icon set in Pict (or Zap, or Jetty) has to reach an *open* drawer,
        // not just the next one opened. Re-listing is enough: the items are
        // unchanged, so this re-reads their artwork rather than rebuilding a tab.
        // Already on the main queue — both sides that fire it hop there first.
        TopDrawerIcons.shared.onIconsInvalidated = { [weak self] in
            self?.refreshOpenDrawer()
        }
        // A preference change reconciles every tab window (re-measure + reposition,
        // and re-list every folder tab). Dragging an appearance slider fires
        // `objectWillChange` continuously, so debounce to coalesce a burst into a
        // single reconcile once the value settles — `objectWillChange` fires *before*
        // the change, and a debounced main-queue delivery reads the updated value.
        preferences.objectWillChange
            .debounce(for: .milliseconds(80), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.reconcile() }
            .store(in: &cancellables)
    }

    func start() { reconcile() }

    // MARK: Reconcile

    /// Brings the on-screen windows in line with the stored tabs and the current
    /// displays. Called on every store change, display change, and appearance
    /// change. See PLAN.md §6 for the park-vs-move-to-main policy.
    func reconcile() {
        let tabs = store.tabs
        let liveIDs = Set(tabs.map(\.id))
        var internallyBlockedHotkeyTabs: [Tab] = []

        for (id, wc) in tabWindows where !liveIDs.contains(id) {
            wc.close()
            tabWindows[id] = nil
            unregisterHotkey(id)
            cancelReConceal(id)
            if openTabID == id { closeDrawer() }
        }

        for tab in tabs {
            let wc = tabWindows[tab.id] ?? makeWindow(for: tab)
            tabWindows[tab.id] = wc
            wc.update(tab: tab)

            switch TabPlacementPolicy.placement(anchoredDisplay: registry.screen(for: tab.anchor.displayUUID),
                                                mainDisplay: DisplayRegistry.primaryScreen,
                                                disconnectPolicy: preferences.disconnectPolicy) {
            case .place(let screen):
                wc.place(on: screen)
                wc.show()
            case .park:
                wc.hide()                      // park until the display returns
                if openTabID == tab.id { closeDrawer() }
            }
            if registerHotkeyIfNeeded(for: tab) {
                internallyBlockedHotkeyTabs.append(tab)
            }
        }

        // A blocked tab may precede its owner in `tabs`. By the end of the first pass
        // every changed/removed owner has released its old registration, so retry only
        // known Top Drawer conflicts once. Keeping this as a bounded pass avoids a nested
        // or re-entrant reconcile while still handling swaps and longer change cycles.
        for tab in internallyBlockedHotkeyTabs {
            registerHotkeyIfNeeded(for: tab)
        }
        // Advertise only hotkeys that are actually live: a spec macOS refused, or one
        // another tab owns, would be a tooltip promise the key can't keep.
        for (id, wc) in tabWindows {
            let label = hotkeys[id].map { entry -> String in
                let combo = entry.spec.combo
                return combo.displayString(keyName: KeyNames.displayName(for: combo.keyCode))
            }
            if wc.model.hotkeyLabel != label { wc.model.hotkeyLabel = label }
        }

        deOverlapStackedTabs()
        restackTabs()
        refreshOpenDrawer()
        refreshConcealment(animated: false)
        updateFreshBadgeTimer()
        updateClipboardMonitoring()
    }

    private func updateClipboardMonitoring() {
        if store.tabs.contains(where: { $0.kind == .clipboard }) {
            clipboardMonitor.start()
        } else {
            clipboardMonitor.stop()
        }
    }

    /// Spaces tabs that share a display + edge so they don't render on top of each
    /// other. Each tab keeps its fractional position; only a tab that would overlap
    /// one already placed snaps to the nearest legal gap. Tabs are placed in stacking
    /// order (`order`, then `position`), so the most-recently-stacked tab — the one
    /// just dragged or added, bumped to the top `order` — is the one that yields,
    /// while the tabs already there stay put.
    ///
    /// Each settled position is **persisted back** (without re-notifying) so the
    /// stored layout is itself legal. That makes the pass idempotent: a later
    /// reconcile — or a neighbour being dragged away — re-derives the same frames and
    /// nothing shifts. Without it, a tab's stored position could stay overlapping and
    /// get re-snapped differently each time, which is what made other tabs jump.
    ///
    /// The open tab is left riding on the drawer face; its new resting frame takes
    /// effect when it closes. See PLAN.md §5.
    private func deOverlapStackedTabs() {
        struct Key: Hashable { let screen: Int; let edge: Edge }
        var groups: [Key: [(wc: TabWindowController, tab: Tab)]] = [:]

        for (id, wc) in tabWindows {
            guard wc.isShown,
                  let screen = wc.currentScreen,
                  let number = screenNumber(screen),
                  let tab = store.tab(id: id) else { continue }
            groups[Key(screen: number, edge: tab.anchor.edge), default: []].append((wc, tab))
        }

        for (key, group) in groups where group.count > 1 {
            // Every member shares this screen (grouped by its number), so any one gives
            // the visible frame the fold snaps within.
            guard let visible = group.first?.wc.currentScreen?.visibleFrame else { continue }
            let wcByID = Dictionary(group.map { ($0.tab.id, $0.wc) }, uniquingKeysWith: { first, _ in first })
            let tabByID = Dictionary(group.map { ($0.tab.id, $0.tab) }, uniquingKeysWith: { first, _ in first })

            // A pill displaced here by the move-to-main policy is a guest: its anchor
            // still names its disconnected display, so it is de-overlapped on screen but
            // its settled fraction is *not* persisted — writing this screen's fraction
            // would corrupt the spot it must restore to when the display returns ("stable
            // restore is sacred"). Own-display tabs persist. The decision lives in
            // TabPlacementPolicy; the controller just applies the frames and anchors.
            let inputs = group.map { entry in
                TabPlacementPolicy.DeOverlapInput(
                    id: entry.tab.id, order: entry.tab.anchor.order, position: entry.tab.anchor.position,
                    restingFrame: entry.wc.restingFrame,
                    isOnOwnDisplay: registry.screen(for: entry.tab.anchor.displayUUID)
                        .map { screenNumber($0) == key.screen } ?? false)
            }

            for result in TabPlacementPolicy.deOverlap(inputs, edge: key.edge,
                                                       gap: EdgeLayout.minTabGap, in: visible) {
                wcByID[result.id]?.setRestingFrame(result.settledFrame)
                if let position = result.persistedPosition, let tab = tabByID[result.id] {
                    var anchor = tab.anchor
                    anchor.position = position
                    store.setAnchor(anchor, forTab: tab.id, notify: false)
                }
            }
        }
    }

    /// Gives tabs that share a display + edge a predictable z-order, so where they
    /// overlap (allowed once `minTabGap` goes negative) the result is always drawn the
    /// same way: the **leading** tab — top on a vertical edge, left on a horizontal one
    /// — sits in front of the ones after it, reading top-to-bottom / left-to-right.
    ///
    /// The open tab is skipped — it sits flush *beside* its own drawer, which floats
    /// above the pills, so its z among them doesn't matter — and every other shown tab
    /// is restacked. Called after layout and when a drawer opens or closes, so the
    /// order is restored even after a reconcile's `show()` re-fronts the pills while a
    /// drawer is open. Pure window ordering — frames are untouched.
    private func restackTabs() {
        struct Key: Hashable { let screen: Int; let edge: Edge }
        var groups: [Key: [(id: UUID, wc: TabWindowController)]] = [:]

        for (id, wc) in tabWindows {
            guard id != openTabID,   // the open tab rides beside its drawer; managed there
                  wc.isShown,
                  let screen = wc.currentScreen,
                  let number = screenNumber(screen),
                  let tab = store.tab(id: id) else { continue }
            groups[Key(screen: number, edge: tab.anchor.edge), default: []].append((id, wc))
        }

        for (key, entries) in groups where entries.count > 1 {
            // ids are unique here — they are `tabWindows` keys — so this never collapses
            // an entry; the duplicate-safe init (matching deOverlapStackedTabs) states that
            // invariant without trapping on a hypothetical dupe.
            let wcByID = Dictionary(entries.map { ($0.id, $0.wc) }, uniquingKeysWith: { first, _ in first })
            // Leading first (front): top on a vertical edge, left on a horizontal one;
            // the id breaks ties (level tabs) so the order is stable. The ordering
            // decision lives in TabDragPolicy; the controller just re-seats the windows.
            let ordered = TabDragPolicy.restackOrder(
                entries.map { .init(id: $0.id, restingFrame: $0.wc.restingFrame) }, edge: key.edge)
                .compactMap { wcByID[$0] }   // total: every ordered id came from `entries`
            // Tuck each tab just below the previous one, so the leading tab stays on top.
            for i in 1..<ordered.count {
                ordered[i].order(below: ordered[i - 1].windowNumber)
            }
        }
    }

    private func screenNumber(_ screen: NSScreen) -> Int? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.intValue
    }

    private func refreshOpenDrawer() {
        guard let id = openTabID,
              let wc = tabWindows[id],
              let tab = store.tab(id: id),
              let screen = wc.currentScreen else { return }
        drawer.refresh(tab: tab, tabFrame: wc.restingFrame, edge: tab.anchor.edge, on: screen)
        if let key = SpotlightWatchKey(tab: tab, preferences: preferences),
           spotlightWatchKey == key,
           let completed = completedSpotlightResult,
           completed.key == key,
           let items = spotlightItems(from: completed.result, for: key) {
            drawer.updateLiveItems(items.applyingIconStyles(from: tab.iconStyles))
        }
        wc.applyFrame(EdgeLayout.openedTabFrame(edge: tab.anchor.edge,
                                                restingTabFrame: wc.restingFrame,
                                                drawerFrame: drawer.openFrame))
        updateFolderWatch()   // the open tab may have changed folder/sort
        updateSpotlightWatch()   // reconcile the keyed Spotlight work for Fresh / system Recents
    }

    private func makeWindow(for tab: Tab) -> TabWindowController {
        let wc = TabWindowController(tab: tab, preferences: preferences)
        let id = tab.id
        wc.onTap = { [weak self] in self?.toggleDrawer(id, reason: .click) }
        wc.onHoverChanged = { [weak self] inside in self?.handleHover(id, inside: inside) }
        wc.onDropURLs = { [weak self] urls in self?.handleTabPillDrop(urls, toTab: id) }
        wc.model.onDragHover = { [weak self] targeted in self?.handleDragHover(id, targeted: targeted) }
        wc.onDragWillBegin = { [weak self] in self?.beginDrag(id) }
        wc.onDragChanged = { [weak self] in self?.previewDrag(id) }
        wc.onDragEnded = { [weak self] in self?.endDrag(id) }
        wc.onCycle = { [weak self] direction in self?.cycleTab(from: id, direction: direction) }
        wc.model.onRequestSettings = { [weak self] in self?.onOpenSettings?(id) }
        wc.model.onDelete = { [weak self] in self?.removeTabAfterConfirming(id) }
        wc.model.onMoveToEdge = { [weak self] edge in self?.moveTab(id, toEdge: edge) }
        return wc
    }

    private func cycleTab(from id: UUID, direction: TabCycling.Direction) {
        let visibleTabs = store.tabs.compactMap { tab -> Tab? in
            guard tabWindows[tab.id]?.isShown == true, let screen = resolvedScreen(for: tab),
                  let display = registry.uuid(for: screen) else { return nil }
            var displayed = tab
            displayed.anchor.displayUUID = display
            return displayed
        }
        let available = Set(visibleTabs.map(\.id))
        guard let next = TabCycling.adjacentID(to: id, direction: direction,
                                             in: visibleTabs, availableIDs: available) else { return }
        openDrawer(next, reason: .hotkey)   // keyboard-driven, like the hotkey itself
    }

    /// Re-anchors a tab to a different edge (pill context menu), keeping its display
    /// and fractional position but **re-stacking it on top** of whatever already lives
    /// on the destination edge — so the de-overlap pass snaps the arriving tab into the
    /// nearest legal gap and leaves the tabs already there put (like a drag or a new
    /// tab), rather than carrying a low order that would shove them aside.
    private func moveTab(_ id: UUID, toEdge edge: Edge) {
        guard let tab = store.tab(id: id), tab.anchor.edge != edge else { return }
        var anchor = tab.anchor
        anchor.edge = edge
        anchor.order = topOrder(onEdge: edge, display: anchor.displayUUID, excluding: id)
        store.setAnchor(anchor, forTab: id)
    }

    // MARK: Drawer open / close

    /// Toggles a tab's drawer from outside its pill — the status-item menu's tab
    /// list. The same path a pill click takes.
    func toggle(tabID: UUID) {
        toggleDrawer(tabID, reason: .click)
    }

    /// Briefly outlines a tab’s pill so it can be found from Settings’ tab list.
    /// Never opens the drawer or moves the tab; a parked tab has no pill on screen,
    /// so there is nothing to highlight.
    func locate(tabID: UUID) {
        guard let wc = tabWindows[tabID], wc.isShown else {
            // The Locate button is disabled for parked tabs, so this is unreachable
            // today; log it so a future hidden state surfaces instead of failing
            // silently (parking is currently the only thing that hides a pill).
            NSLog("Top Drawer: locate(tabID:) ignored — no visible pill for \(tabID)")
            return
        }
        wc.locate()
    }

    private func toggleDrawer(_ id: UUID, reason: DrawerOpenReason) {
        if openTabID == id { closeDrawer() } else { openDrawer(id, reason: reason) }
    }

    private func openDrawer(_ id: UUID, reason: DrawerOpenReason) {
        guard let wc = tabWindows[id],
              let tab = store.tab(id: id),
              // Resolve the tab's screen *live* rather than trusting a possibly-stale
              // `currentScreen`: a parked tab (its display disconnected, default policy)
              // keeps its old screen reference, so a hotkey/spring-open must not slide a
              // drawer out onto a detached display. See BACKLOG.md's legacy ID index (B3).
              let screen = resolvedScreen(for: tab) else { return }
        previewController.close()
        previewIsOpen = false
        folderBrowser.close()
        drawerInteractionGeneration &+= 1
        if openTabID == nil { handBackApp = NSWorkspace.shared.frontmostApplication }
        if let prev = openTabID, prev != id {
            tabWindows[prev]?.setOpen(false)
            tabWindows[prev]?.restoreResting()
        }
        cancelHoverClose()
        cancelReConceal(id)
        cancelSpringOpen()
        openTabID = id
        drawerSessionID = UUID()
        activeLaunchRequestID = nil
        restackTabs()   // re-seat the resting tabs (esp. a just-closed previous tab) below the new open one
        wc.reveal(duration: 0)   // restore a concealed (slid-off / sliver) tab to full size before opening
        wc.setOpen(true)
        refreshConcealment(animated: false)   // a drawer is open → suspend the edge-hover monitor
        let duration = animationDuration
        // The drawer slides out flush against the screen edge (centered on the
        // tab's resting position); the tab slides onto the drawer's inner face.
        if tab.kind == .clipboard { clipboardMonitor.captureChanges() }
        drawer.show(tab: tab, tabFrame: wc.restingFrame, edge: tab.anchor.edge, on: screen,
                    duration: duration, reason: reason)
        let openedTab = EdgeLayout.openedTabFrame(edge: tab.anchor.edge,
                                                  restingTabFrame: wc.restingFrame,
                                                  drawerFrame: drawer.openFrame)
        wc.animate(to: openedTab, duration: duration)
        startMonitoring()
        updateFolderWatch()   // live-refresh a folder tab while its drawer is open
        updateSpotlightWatch()   // gather Fresh / system-Recents items via Spotlight
    }

    private func closeDrawer(focus: FocusAfterClose = .previousApp) {
        cancelSpringOpen()
        previewController.close()
        previewIsOpen = false
        folderBrowser.close()
        cancelHoverClose()
        if openTabID != nil { drawerInteractionGeneration &+= 1 }
        let duration = animationDuration
        if let id = openTabID, let wc = tabWindows[id] {
            wc.setOpen(false)
            wc.animate(to: wc.restingFrame, duration: duration)   // slide the tab back to the edge
        }
        openTabID = nil
        drawerSessionID = nil
        activeLaunchRequestID = nil
        restackTabs()   // the tab rejoins its edge stack → restore the predictable z-order
        drawer.hide(duration: duration)
        stopMonitoring()
        stopFolderWatch()
        stopSpotlightWatch()
        refreshConcealment(animated: true)   // drawer closed → resume auto-hide/fade
        let previousApp = handBackApp
        handBackApp = nil
        if focus == .previousApp { ModalActivation.handBackIfIdle(to: previousApp) }
    }

    /// The screen a tab should currently appear on: its anchored display if present,
    /// or the main display under the move-to-main policy, otherwise `nil` (parked).
    /// Mirrors the placement decision in `reconcile`, so a drawer only opens where
    /// the tab is actually shown.
    private func resolvedScreen(for tab: Tab) -> NSScreen? {
        switch TabPlacementPolicy.placement(anchoredDisplay: registry.screen(for: tab.anchor.displayUUID),
                                            mainDisplay: DisplayRegistry.primaryScreen,
                                            disconnectPolicy: preferences.disconnectPolicy) {
        case .place(let screen): return screen
        case .park: return nil
        }
    }

    /// Drawer open/close animation duration; 0 when *Reduce Motion* is on.
    private var animationDuration: TimeInterval {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { return 0 }
        return max(0, preferences.animationMs / 1000.0)
    }

    // MARK: Effective behavior

    /// A tab's behavior with the hover / auto-hide fields it doesn't override filled
    /// in from the global defaults (`Preferences.newTabOpenOnHover` / `newTabAutoHide`).
    /// Read live at interaction time, so changing a global default takes effect on the
    /// next hover / click-outside without touching any stored tab. See BACKLOG.md's legacy ID index (I3).
    private func effectiveBehavior(_ tab: Tab) -> TabBehavior {
        tab.behavior.resolved(openOnHoverDefault: preferences.newTabOpenOnHover,
                              autoHideDefault: preferences.newTabAutoHide)
    }

    // MARK: Hover (hover-to-open tabs)

    private func handleHover(_ id: UUID, inside: Bool) {
        guard let tab = store.tab(id: id), effectiveBehavior(tab).openOnHover else { return }
        if inside {
            cancelHoverClose()
            // Already open: the pill rides the open drawer's inner face, so the
            // cursor re-entering it fires onHover(true) constantly. Re-running
            // openDrawer would replay the whole show — wiping an active
            // type-to-find filter, reloading a notes editor, and restarting the
            // open animation from alpha 0. (handleDragHover has the same guard.)
            guard openTabID != id else { return }
            openDrawer(id, reason: .hover)
        } else {
            scheduleHoverClose()
        }
    }

    private func scheduleHoverClose() {
        cancelHoverClose()
        guard !drawer.isResizing, !previewIsOpen, !folderBrowser.isShown else { return }
        let work = DispatchWorkItem { [weak self] in self?.closeDrawer() }
        pendingHoverClose = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func cancelHoverClose() {
        pendingHoverClose?.cancel()
        pendingHoverClose = nil
    }

    private func resumeHoverClose() {
        guard let id = openTabID, let tab = store.tab(id: id), let wc = tabWindows[id],
              effectiveBehavior(tab).openOnHover else { return }
        let mouse = NSEvent.mouseLocation
        if !drawer.frame.contains(mouse), !wc.frame.contains(mouse) { scheduleHoverClose() }
    }

    // MARK: Auto-hide / auto-fade (Dock-style concealment)

    /// Tabs eligible for concealment right now: on screen, with a concealment style,
    /// not the open tab, and not being dragged.
    private func concealableTabs() -> [(id: UUID, wc: TabWindowController)] {
        tabWindows.compactMap { id, wc in
            guard wc.isShown, wc.concealmentStyle != .never,
                  id != openTabID, id != draggingTabID, store.tab(id: id) != nil else { return nil }
            return (id, wc)
        }
    }

    /// Re-evaluates concealment for every concealable tab against the current cursor
    /// and starts/stops the edge-hover monitor. While a drawer is open, concealment
    /// is suspended entirely (the monitor is torn down). `animated` is false for the
    /// instant snap on reconcile/launch and true for live transitions.
    private func refreshConcealment(animated: Bool) {
        guard openTabID == nil else { stopRevealMonitoring(); return }
        let tabs = concealableTabs()
        guard !tabs.isEmpty else { stopRevealMonitoring(); return }
        startRevealMonitoring()
        evaluateConcealment(tabs, animated: animated)
    }

    /// Reveals or conceals every concealable tab for the current cursor. With
    /// `revealAllConcealedTogether` on, hovering *any* tab's reveal zone reveals them
    /// all (and they re-hide together once the cursor leaves every zone); otherwise
    /// each tab follows only its own zone. The shared core of the reconcile snap and
    /// the live mouse-moved monitor.
    private func evaluateConcealment(_ tabs: [(id: UUID, wc: TabWindowController)], animated: Bool) {
        let mouse = NSEvent.mouseLocation
        // While a file is being dragged near a concealed tab, pre-reveal it from a more
        // generous "peek" margin so spring-loading has a full pill to aim at. The margin
        // choice and the reveal decision (incl. reveal-all-together) live in SpringLoadPolicy.
        let slop = SpringLoadPolicy.slop(peeking: fileBeingDragged())
        let reveals = SpringLoadPolicy.reveals(
            zones: tabs.map { $0.wc.restingFrame.insetBy(dx: -slop, dy: -slop) },
            mouse: mouse, revealAllTogether: preferences.revealAllConcealedTogether)
        for (index, (id, wc)) in tabs.enumerated() {
            applyRevealState(id: id, wc: wc, reveal: reveals[index], animated: animated)
        }
    }

    /// Whether a file drag is currently in progress — gates the drag-over peek.
    /// A real drag session writes the drag pasteboard *after* the mouse-down, so a
    /// file drag is: left button down, AND the drag pasteboard's `changeCount` has
    /// advanced past the value stamped at the press. The pasteboard *retaining* the
    /// previous drag's files proves nothing — without the stamp, any window drag or
    /// text selection after the session's first file drag false-positived the peek.
    /// The (out-of-process) content read happens once per drag session, cached by
    /// `changeCount`, not once per mouse-moved event.
    private func fileBeingDragged() -> Bool {
        guard NSEvent.pressedMouseButtons & 0x1 != 0 else { return false }
        let pasteboard = NSPasteboard(name: .drag)
        let count = pasteboard.changeCount
        guard count != dragPasteboardCountAtPress else { return false }
        if let cached = dragPasteboardCanReadFiles, cached.count == count { return cached.canRead }
        let canRead = pasteboard.canReadObject(forClasses: [NSURL.self],
                                               options: [.urlReadingFileURLsOnly: true])
        dragPasteboardCanReadFiles = (count, canRead)
        return canRead
    }

    /// Stamps the drag pasteboard's `changeCount` at a mouse-down, so a subsequent
    /// drag counts as a *file* drag only if the pasteboard was rewritten after the
    /// press (i.e. a real drag session started).
    private func stampDragPasteboardAtPress() {
        dragPasteboardCountAtPress = NSPasteboard(name: .drag).changeCount
    }

    /// Applies one tab's reveal decision: reveal it, or — when it should hide —
    /// schedule the delayed re-conceal (animated pass) or snap it hidden at once.
    private func applyRevealState(id: UUID, wc: TabWindowController, reveal: Bool, animated: Bool) {
        let duration = animated ? animationDuration : 0
        switch SpringLoadPolicy.revealTransition(reveal: reveal, isConcealed: wc.isConcealed, animated: animated) {
        case .reveal:
            cancelReConceal(id)
            wc.reveal(duration: duration)
        case .keepConcealed:
            cancelReConceal(id)   // already hidden — nothing to schedule
        case .scheduleReConceal:
            scheduleReConceal(id)
        case .concealNow:
            cancelReConceal(id)
            wc.conceal(duration: 0)
        }
    }

    /// The screen region whose hover reveals a concealed tab.
    private func revealZone(for wc: TabWindowController) -> CGRect {
        wc.restingFrame.insetBy(dx: -SpringLoadPolicy.revealSlop, dy: -SpringLoadPolicy.revealSlop)
    }

    /// Whether the current cursor location warrants `wc` staying revealed: it's in the
    /// tab's own reveal zone, or — with `revealAllConcealedTogether` — in any
    /// concealable tab's zone. Used to gate the delayed re-conceal so grouped tabs
    /// stay out while the cursor is over any of them.
    private func cursorReveals(_ wc: TabWindowController) -> Bool {
        let mouse = NSEvent.mouseLocation
        if revealZone(for: wc).contains(mouse) { return true }
        guard preferences.revealAllConcealedTogether else { return false }
        return concealableTabs().contains { revealZone(for: $0.wc).contains(mouse) }
    }

    private func scheduleReConceal(_ id: UUID) {
        guard pendingReConceal[id] == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingReConceal[id] = nil
            guard id != self.openTabID, id != self.draggingTabID, let wc = self.tabWindows[id] else { return }
            // Only conceal if the cursor still doesn't warrant revealing this tab — its
            // own zone, or (with "reveal all together") any concealable tab's zone.
            if !self.cursorReveals(wc) {
                wc.conceal(duration: self.animationDuration)
            }
        }
        pendingReConceal[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + SpringLoadPolicy.reConcealDelay, execute: work)
    }

    private func cancelReConceal(_ id: UUID) {
        pendingReConceal[id]?.cancel()
        pendingReConceal[id] = nil
    }

    private func handleRevealMouseMoved() {
        evaluateConcealment(concealableTabs(), animated: true)
    }

    private func startRevealMonitoring() {
        // Mouse-moved monitors need no permission (unlike key monitors / event taps).
        if revealMonitorGlobal == nil {
            // `.leftMouseDragged` (in addition to `.mouseMoved`) so a file drag from
            // Finder toward a concealed tab triggers the peek even though the cursor
            // isn't "moving" in the plain sense while the button is held.
            // `.leftMouseDown` stamps the drag pasteboard's changeCount at the press,
            // which is what lets `fileBeingDragged` tell a real file drag apart from
            // a window drag over the previous drag's leftover pasteboard.
            revealMonitorGlobal = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .leftMouseDown]) { [weak self] event in
                if event.type == .leftMouseDown {
                    self?.stampDragPasteboardAtPress()
                } else {
                    self?.handleRevealMouseMoved()
                }
            }
        }
        if revealMonitorLocal == nil {
            revealMonitorLocal = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown]) { [weak self] event in
                if event.type == .leftMouseDown {
                    self?.stampDragPasteboardAtPress()
                } else {
                    self?.handleRevealMouseMoved()
                }
                return event
            }
        }
    }

    private func stopRevealMonitoring() {
        if let m = revealMonitorGlobal { NSEvent.removeMonitor(m); revealMonitorGlobal = nil }
        if let m = revealMonitorLocal { NSEvent.removeMonitor(m); revealMonitorLocal = nil }
        pendingReConceal.values.forEach { $0.cancel() }
        pendingReConceal.removeAll()
    }

    // MARK: Drag-to-reposition (snap-to-edge preview)

    private func beginDrag(_ id: UUID) {
        closeDrawer()
        draggingTabID = id
        lastSnapGuide = nil
        cancelReConceal(id)
        tabWindows[id]?.reveal(duration: 0)   // a slid-off / faded tab becomes fully grabbable
        dragLocked = store.tab(id: id)?.locked ?? false
        if let wc = tabWindows[id] { dragLength = wc.contentLength }
    }

    /// Live preview while dragging: the pill stays attached to the nearest edge and
    /// slides along it to the cursor — but **snapped into the nearest legal gap**
    /// among the tabs already on that edge, so you see exactly where it will land and
    /// the tabs already there never move. Reshapes as it crosses to a new edge. A
    /// locked tab doesn't move.
    private func previewDrag(_ id: UUID) {
        guard !dragLocked, let wc = tabWindows[id], let target = dragTarget() else { return }
        // Fire the alignment haptic the moment the pill magnetizes to a new guide.
        let guide = magnetized(target, excluding: id).guide
        let haptic = TabDragPolicy.alignmentHaptic(current: guide, previous: lastSnapGuide)
        if haptic.fire {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .drawCompleted)
        }
        lastSnapGuide = haptic.guide
        let frame = snappedDragFrame(id, wc: wc, target: target)
        wc.previewSnap(toFrame: frame, edge: target.edge, on: target.screen)
    }

    /// The drag target's position magnetized to the quarter guides (0/¼/½/¾/1) and to
    /// neighboring tabs' positions, plus the guide it locked onto (`nil` = free) for
    /// haptic timing.
    private func magnetized(_ target: (screen: NSScreen, edge: Edge, position: Double),
                            excluding id: UUID) -> (position: Double, guide: Double?) {
        let vf = target.screen.visibleFrame
        let neighbors = restingFrames(onEdge: target.edge, screen: target.screen, excluding: id).map {
            EdgeLayout.position(forPoint: CGPoint(x: $0.midX, y: $0.midY), edge: target.edge, in: vf)
        }
        return TabDragPolicy.magnetize(position: target.position, neighbors: neighbors)
    }

    /// Commit the **snapped** position on release — the same legal slot the preview
    /// showed — so the pill stays exactly where it appeared rather than jumping. A
    /// locked tab doesn't move.
    private func endDrag(_ id: UUID) {
        draggingTabID = nil
        lastSnapGuide = nil
        defer { refreshConcealment(animated: true) }   // re-arm auto-hide/fade for the dropped tab
        guard !dragLocked else { return }
        guard let wc = tabWindows[id], let target = dragTarget(),
              let uuid = registry.uuid(for: target.screen) else {
            // Couldn't resolve a drop target (e.g. released over no known display):
            // snap the pill back to its stored resting frame instead of leaving it
            // stranded at the preview position until an unrelated reconcile.
            reconcile()
            return
        }
        let snapped = snappedDragFrame(id, wc: wc, target: target)
        let position = EdgeLayout.position(forTabFrame: snapped, edge: target.edge,
                                           in: target.screen.visibleFrame)
        // Stack the dropped tab on top of whatever shares its (new) edge, so the
        // de-overlap pass treats it as the newcomer that yields — though it already
        // sits in a legal slot, so nothing actually has to move.
        let order = topOrder(onEdge: target.edge, display: uuid, excluding: id)
        store.setAnchor(ScreenAnchor(displayUUID: uuid, edge: target.edge, position: position, order: order), forTab: id)
    }

    /// The dragged pill's frame snapped into the nearest legal gap among the other
    /// tabs sharing the target edge/screen — the slot it shows mid-drag and keeps on
    /// release. The other tabs are taken at their current resting frames and left
    /// untouched.
    private func snappedDragFrame(_ id: UUID, wc: TabWindowController,
                                  target: (screen: NSScreen, edge: Edge, position: Double)) -> CGRect {
        let position = magnetized(target, excluding: id).position
        let tentative = wc.dragFrame(edge: target.edge, position: position,
                                     length: dragLength, on: target.screen)
        let others = restingFrames(onEdge: target.edge, screen: target.screen, excluding: id)
        return EdgeLayout.snappedAlongEdge(incoming: tentative, fixed: others, edge: target.edge,
                                           gap: EdgeLayout.minTabGap, in: target.screen.visibleFrame)
    }

    /// The resting frames of the shown tabs on `edge`/`screen`, excluding `id` — the
    /// fixed obstacles a dragged or re-placed tab snaps around.
    private func restingFrames(onEdge edge: Edge, screen: NSScreen, excluding id: UUID) -> [CGRect] {
        guard let number = screenNumber(screen) else { return [] }
        return tabWindows.compactMap { tid, wc in
            guard tid != id, wc.isShown,
                  let s = wc.currentScreen, screenNumber(s) == number,
                  store.tab(id: tid)?.anchor.edge == edge else { return nil }
            return wc.restingFrame
        }
    }

    /// One past the highest `order` among the tabs sharing `edge` on `display`
    /// (ignoring `excluding`) — the stacking slot for a freshly placed tab, so the
    /// de-overlap pass treats it as the newcomer that yields.
    private func topOrder(onEdge edge: Edge, display uuid: String, excluding id: UUID? = nil) -> Int {
        let orders = store.tabs
            .filter { $0.id != id && $0.anchor.edge == edge && $0.anchor.displayUUID == uuid }
            .map(\.anchor.order)
        return TabDragPolicy.nextStackOrder(existingOrders: orders)
    }

    /// The screen / edge / position the dragged pill should snap to, from the
    /// current global cursor location.
    private func dragTarget() -> (screen: NSScreen, edge: Edge, position: Double)? {
        let mouse = NSEvent.mouseLocation
        guard let screen = screenContaining(mouse) else { return nil }
        let visible = screen.visibleFrame
        let edge = nearestEdge(to: mouse, in: visible)
        let position = EdgeLayout.position(forPoint: mouse, edge: edge, in: visible)
        return (screen, edge, position)
    }

    private func screenContaining(_ point: CGPoint) -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(point) }
            ?? NSScreen.screens.min { squaredDistance($0.frame, point) < squaredDistance($1.frame, point) }
    }

    private func nearestEdge(to p: CGPoint, in vf: CGRect) -> Edge {
        let distances: [(Edge, CGFloat)] = [
            (.left, abs(p.x - vf.minX)),
            (.right, abs(vf.maxX - p.x)),
            (.top, abs(vf.maxY - p.y)),
            (.bottom, abs(p.y - vf.minY)),
        ]
        return distances.min { $0.1 < $1.1 }?.0 ?? .right
    }

    private func squaredDistance(_ rect: CGRect, _ p: CGPoint) -> CGFloat {
        let dx = p.x - rect.midX, dy = p.y - rect.midY
        return dx * dx + dy * dy
    }

    // MARK: File drops & spring-loading

    private func handleTabPillDrop(_ urls: [URL], toTab id: UUID) {
        guard let tab = store.tab(id: id) else { return }
        let accepted = tab.kind == .items ? urls : urls.filter(\.isFileURL)
        handleFileDrop(accepted, target: nil, toTab: id)
    }

    /// Routes files **and web links** dropped on a tab/drawer. Occupied targets carry
    /// displayed item identity, while both occupied and empty targets may carry an
    /// unambiguous top-level placement slot. A nil target is the tab pill / drawer
    /// background. Dropping on an **app** opens with it; dropping on a **folder** files
    /// the files into it; otherwise items are added or filed into the mirrored directory.
    /// Web links can only be added to an items tab, though an app can still open them.
    private func handleFileDrop(_ urls: [URL], target dropTarget: ExternalDropTarget?, toTab id: UUID) {
        guard !urls.isEmpty, let tab = store.tab(id: id) else { return }
        let fileURLs = urls.filter { $0.isFileURL }
        // The AppKit path reports only what SwiftUI is actually displaying. Resolve
        // occupied IDs against that same view context, including open-group children
        // and flattened search results; never re-list or reinterpret a local slot.
        let target = drawer.model.item(forExternalDropTarget: dropTarget)
        let placementSlot = dropTarget?.topLevelPlacementSlot

        if let target, target.kind == .application {
            ItemLauncher.open(urls, withApp: target)   // files *or* links → open-with
            return
        }
        if let target, target.kind == .trash {
            // Trashing can block (slow/network volumes), so it runs off the main
            // thread; the poof plays when the files actually vanished.
            let poofAt = NSEvent.mouseLocation
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let trashed = self?.trashService.trash(urls) ?? false
                DispatchQueue.main.async {
                    guard let self else { return }
                    if trashed {
                        // The classic "poof" where the files vanished into the Trash.
                        NSAnimationEffect.poof.show(centeredAt: poofAt,
                                                    size: NSSize(width: 32, height: 32), completionHandler: {})
                    } else {
                        // A single Bool can't say *which* files failed, so the
                        // message claims nothing about partial success.
                        self.drawer.model.actionError = "Couldn't move items to the Trash."
                    }
                    // Refreshed even on failure: a partially-failed batch still moves
                    // the files that did succeed, so the Trash icon and folder listing
                    // may have changed.
                    self.drawer.model.iconNonce += 1   // re-resolve the Trash icon
                    if tab.kind == .folder { self.refreshOpenDrawer() }
                }
            }
            return
        }
        if let target, target.kind == .folder {
            guard let directory = BookmarkResolver.url(for: target) else { return }
            moveFilesWithUndo(fileURLs, into: directory)   // only files can be filed in
            if tab.kind == .folder { refreshOpenDrawer() }
            return
        }

        switch tab.kind {
        case .notes, .disks, .network, .cloud, .recents, .fresh, .clipboard:
            return   // only items and folder tabs accept drops
        case .folder:
            guard let directory = FolderLister.resolveFolder(tab) else { return }
            moveFilesWithUndo(fileURLs, into: directory)
            if openTabID == id { refreshOpenDrawer() } else { openDrawer(id, reason: .drop) }
        case .items:
            let dropped = urls.map { DrawerItem.fromDroppedURL($0) }   // files & links, in drop order
            // Add, dedup, and optionally place the whole drop in one store mutation.
            store.addItems(dropped, toTab: id, startingAt: placementSlot)
            if openTabID != id { openDrawer(id, reason: .drop) }   // a store change already refreshed an open drawer
        }
    }

    /// Spring-loads a tab: hovering it with a file drag opens its drawer after a
    /// short delay, so the file can be dropped onto the drawer's contents.
    private func handleDragHover(_ id: UUID, targeted: Bool) {
        switch SpringLoadPolicy.springAction(isTargeted: targeted, isOpen: openTabID == id) {
        case .cancel:
            cancelSpringOpen(for: id)
        case .alreadyOpen:
            break
        case .scheduleOpen:
            cancelSpringOpen()
            let work = DispatchWorkItem { [weak self] in
                self?.pendingSpringOpen = nil
                self?.pendingSpringOpenTabID = nil
                // A soft tick as the spring finally releases — the sibling of the
                // drag-snap alignment haptic, marking "the drawer is opening under you".
                NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
                self?.openDrawer(id, reason: .springLoad)
            }
            pendingSpringOpen = work
            pendingSpringOpenTabID = id
            DispatchQueue.main.asyncAfter(deadline: .now() + SpringLoadPolicy.springOpenDelay, execute: work)
        }
    }

    private func cancelSpringOpen(for id: UUID? = nil) {
        guard id == nil || pendingSpringOpenTabID == id else { return }
        pendingSpringOpen?.cancel()
        pendingSpringOpen = nil
        pendingSpringOpenTabID = nil
    }

    // MARK: Hotkeys

    /// Returns `true` only when another live Top Drawer registration owns the spec and
    /// the caller should include the tab in the bounded second registration pass.
    @discardableResult
    private func registerHotkeyIfNeeded(for tab: Tab) -> Bool {
        let spec = tab.hotkey
        let usable = spec.map { $0.combo.isUsableGlobalHotkey } ?? false
        // Another *live* Top Drawer registration under the same spec. Excludes this tab,
        // so it's unaffected by releasing this tab's own (stale) registration first.
        let ownedByOther = spec.map { s in hotkeys.contains { $0.key != tab.id && $0.value.spec == s } } ?? false
        let decision = HotkeyRegistrationPolicy.decide(
            spec: spec, usable: usable, existing: hotkeys[tab.id]?.spec,
            cachedFailure: failedHotkeySpecs[tab.id], ownedByOtherTab: ownedByOther)

        // The policy chose the branch; the controller performs the registrar / cache effects.
        switch decision {
        case .unregister:
            unregisterHotkey(tab.id)
        case .keepExisting, .skipCachedFailure:
            break
        case .releaseStaleThenDefer:
            // Release the stale registration (this also clears its cached failure); the
            // bounded second pass retries once the owner frees the spec.
            unregisterHotkey(tab.id)
        case .deferToOwner:
            // No stale registration to release, but clear any old cached failure so the
            // bounded pass stays free to retry — mirrors the original ordering.
            failedHotkeySpecs[tab.id] = nil
        case .releaseStaleThenRegister:
            unregisterHotkey(tab.id)
            if let spec { registerHotkey(spec, for: tab.id) }
        case .register:
            failedHotkeySpecs[tab.id] = nil
            if let spec { registerHotkey(spec, for: tab.id) }
        }
        return HotkeyRegistrationPolicy.isBlocked(decision)
    }

    /// Asks the registrar to register `spec` for a tab, recording success in `hotkeys` and
    /// an external failure in `failedHotkeySpecs` (so unrelated reconciles don't retry it).
    private func registerHotkey(_ spec: HotkeySpec, for id: UUID) {
        // Start from a clean slate for `id`: the registrar retains the CarbonHotkey
        // (the old code held it in `hotkeys` alone, so an overwrite self-healed via ARC
        // deinit). Release and drop any stale entry so neither branch below can strand it —
        // a successful register overwrites cleanly, and a failed one leaves no dead token
        // whose (old) spec would disagree with `failedHotkeySpecs[id]` (the new spec). A
        // no-op on the normal unregister-then-register paths (`hotkeys[id]` is already nil).
        if let stale = hotkeys[id]?.token {
            hotkeyRegistrar.unregister(stale)
            hotkeys[id] = nil
        }
        if let token = hotkeyRegistrar.register(spec.combo, onPressed: { [weak self] in self?.toggleDrawer(id, reason: .hotkey) }) {
            hotkeys[id] = (token, spec)
            failedHotkeySpecs[id] = nil
        } else {
            failedHotkeySpecs[id] = spec
        }
    }

    private func unregisterHotkey(_ id: UUID) {
        if let token = hotkeys[id]?.token { hotkeyRegistrar.unregister(token) }
        hotkeys[id] = nil
        failedHotkeySpecs[id] = nil
    }

    // MARK: Drawer wiring & launching

    private func wireDrawer() {
        previewController.onClose = { [weak self] in
            guard let self else { return }
            self.previewIsOpen = false
            self.resumeHoverClose()
        }
        folderBrowser.onClose = { [weak self] in self?.resumeHoverClose() }
        drawer.onFrameChanged = { [weak self] frame in
            guard let self, let id = self.openTabID, let wc = self.tabWindows[id],
                  let tab = self.store.tab(id: id) else { return }
            wc.applyFrame(EdgeLayout.openedTabFrame(edge: tab.anchor.edge,
                                                    restingTabFrame: wc.restingFrame, drawerFrame: frame))
        }
        drawer.onNotesSizeChanged = { [weak self] size, documentID in
            self?.store.setNotesSize(size, forTab: documentID)
        }
        drawer.onResizeEnded = { [weak self] in
            guard let self, let id = self.openTabID, let wc = self.tabWindows[id],
                  let tab = self.store.tab(id: id), self.effectiveBehavior(tab).openOnHover else { return }
            let mouse = NSEvent.mouseLocation
            if !self.drawer.frame.contains(mouse), !wc.frame.contains(mouse) { self.scheduleHoverClose() }
        }
        drawer.model.onLaunch = { [weak self] item in self?.launch(item) }
        drawer.model.onLaunchExternally = { [weak self] item in self?.launchExternally(item) }
        drawer.model.onPreviewItem = { [weak self] item in self?.previewItem(item) }
        drawer.model.onBrowseFolder = { [weak self] item in self?.browseFolder(item) }
        drawer.model.onPreviewWebsite = { [weak self] item in self?.previewWebsite(item) }
        drawer.model.onOpenWith = { [weak self] item, application in self?.openWith(item, application: application) }
        drawer.model.onToggleItemLock = { [weak self] item in
            guard let self, let id = self.openTabID else { return }
            self.store.setItemLock(item.isLocked ? .unlocked : .locked, forItem: item.id, inTab: id)
        }
        drawer.model.onRemoveItem = { [weak self] item in
            guard let self, let id = self.openTabID,
                  !self.drawer.model.isRemovalLocked(item) else { return }
            // "Delete Group" dissolves the container and returns its children to the
            // top level, so nothing vanishes and there is no poof.
            if item.isGroup {
                self.store.dissolveGroup(id: item.id, fromTab: id)
                return
            }
            // The classic poof, same as drop-on-Trash — physical feedback that the
            // item left the grid (only the launcher entry goes; the file stays put).
            NSAnimationEffect.poof.show(centeredAt: NSEvent.mouseLocation,
                                        size: NSSize(width: 32, height: 32), completionHandler: {})
            self.store.removeItem(id: item.id, fromTab: id)
        }
        drawer.model.onRevealItem = { item in ItemLauncher.revealInFinder(item) }
        drawer.model.onEmptyTrash = { [weak self] in self?.emptyTrash() }
        drawer.model.onRenameItem = { [weak self] item in self?.renameItem(item) }
        drawer.model.onChangeItemIcon = { [weak self] item in self?.changeItemIcon(item) }
        drawer.model.onResetItemIcon = { [weak self] item in self?.resetItemIcon(item) }
        drawer.model.onCustomizeItemIcon = { [weak self] item in self?.customizeIcon(item) }
        drawer.model.onEjectItem = { [weak self] item in self?.ejectDisk(item) }
        drawer.model.onEjectAll = { [weak self] in self?.ejectAllDisks() }
        drawer.model.onDropFiles = { [weak self] urls, target in
            guard let self, let id = self.openTabID else { return }
            self.handleFileDrop(urls, target: target, toTab: id)
        }
        drawer.model.onMouseEntered = { [weak self] in self?.cancelHoverClose() }
        drawer.model.onMouseExited = { [weak self] in
            guard let self, let id = self.openTabID, let tab = self.store.tab(id: id) else { return }
            if self.effectiveBehavior(tab).openOnHover { self.scheduleHoverClose() }
        }
        drawer.model.onPlaceItem = { [weak self] itemID, slot in
            guard let self, let id = self.openTabID else { return }
            self.store.placeItem(itemID, atSlot: slot, inTab: id)
        }
        drawer.model.onGroupItems = { [weak self] draggedID, targetID in
            guard let self, let id = self.openTabID else { return }
            self.store.groupItems(draggedID: draggedID, ontoTargetID: targetID, inTab: id)
        }
        drawer.model.onPlaceInGroup = { [weak self] itemID, slot in
            guard let self, let id = self.openTabID,
                  let groupID = self.drawer.model.openGroupID else { return }
            self.store.placeItemInGroup(itemID, atSlot: slot, groupID: groupID, inTab: id)
        }
        drawer.model.onRemoveFromGroup = { [weak self] itemID, groupID in
            guard let self, let id = self.openTabID else { return }
            self.store.removeFromGroup(childID: itemID, groupID: groupID, inTab: id)
        }
        drawer.model.onRenameGroup = { [weak self] groupID, name in
            guard let self, let id = self.openTabID else { return }
            self.store.renameGroup(groupID: groupID, to: name, inTab: id)
        }
        drawer.model.onOpenSettings = { [weak self] in
            guard let self, let id = self.openTabID else { return }
            self.closeDrawer(focus: .unchanged)   // Settings takes the keyboard next
            self.onOpenSettings?(id)
        }
        drawer.model.onToggleLocked = { [weak self] in
            guard let self, let id = self.openTabID else { return }
            let locked = self.store.tab(id: id)?.locked ?? false
            self.store.setLocked(!locked, forTab: id)
        }
        drawer.model.onNotesChanged = { [weak self] text, documentID in
            guard let self else { return }
            // A pending quit is waiting for this edit to land in the store, so end that
            // wait whichever way this ends: an unknown tab must not leave the quit
            // waiting for the timeout.
            defer { self.finishNotesFlush() }
            // Saved against the note the editor named, which is not necessarily the
            // open tab any more: a flushed edit arrives after the drawer closed
            // (`openTabID` is already nil) or after the user moved to another tab.
            // The store is the last word on whether that note exists.
            guard self.store.tab(id: documentID) != nil else {
                NSLog("Notes editor: refused an edit for unknown tab \(documentID)")
                return
            }
            self.store.setNotes(text, forTab: documentID)
        }
        drawer.model.onOpenNoteLink = { url in
            // The editor never navigates itself; an explicit Cmd/Ctrl-click on a link
            // is the only path out of a note. Only http(s) gets this far (the editor
            // and the session both refuse other schemes).
            NSWorkspace.shared.open(url)
        }
        drawer.model.onOpenFolder = { [weak self] in
            guard let self, let id = self.openTabID, let tab = self.store.tab(id: id),
                  let url = FolderLister.resolveFolder(tab) else { return }
            NSWorkspace.shared.open(url)
        }
        drawer.model.onClearRecents = { [weak self] in
            guard let self else { return }
            RecentsStore.shared.clear()
            if self.openTabID.flatMap({ self.store.tab(id: $0) })?.kind == .recents { self.refreshOpenDrawer() }
        }
        drawer.model.onCopyClipboardEntry = { [weak self] id in self?.copyClipboardEntry(id) }
        drawer.model.onRemoveClipboardEntry = { [weak self] id in self?.clipboardHistory.remove(id: id) }
        drawer.model.onClearClipboardHistory = { [weak self] in
            self?.clipboardMonitor.clearHistory()
            self?.drawer.model.clipboardError = nil
        }
    }

    private func copyClipboardEntry(_ id: UUID) {
        guard let tabID = openTabID, let tab = store.tab(id: tabID), tab.kind == .clipboard else { return }
        guard clipboardMonitor.copyEntry(id: id) else {
            drawer.model.clipboardError = "Couldn't copy this entry. Try again."
            return
        }
        drawer.model.clipboardError = nil
        if !tab.behavior.keepOpenAfterLaunch { closeDrawer() }
    }

    private func launch(_ item: DrawerItem) {
        guard let tabID = openTabID, let tab = store.tab(id: tabID) else { return }
        if item.kind == .folder, tab.behavior.folderOpening == .popover {
            browseFolder(item)
            return
        }
        if item.kind == .url, tab.behavior.websiteOpening == .popover,
           let url = item.url, ItemPreviewPolicy.isWebsite(url) {
            previewWebsite(item)
            return
        }
        launchExternally(item)
    }

    private func browseFolder(_ item: DrawerItem) {
        guard item.kind == .folder, openTabID != nil, let session = drawerSessionID else { return }
        activeLaunchRequestID = nil
        previewController.close()
        previewIsOpen = false
        cancelHoverClose()
        drawer.browseFolder(item, using: folderBrowser,
            onLaunch: { [weak self] item in
                guard self?.drawerSessionID == session else { return }
                self?.launchExternally(item)
            },
            onReveal: { [weak self] item in
                guard self?.drawerSessionID == session else { return }
                ItemLauncher.revealInFinder(item)
            },
            onPreview: { [weak self] item in
                guard self?.drawerSessionID == session else { return }
                self?.previewItem(item)
            })
    }

    private func previewItem(_ item: DrawerItem) {
        guard openTabID != nil else { return }
        activeLaunchRequestID = nil
        guard ItemPreviewPolicy.canPreview(item),
              let url = BookmarkResolver.url(for: item) else {
            drawer.model.actionError = "This item is unavailable for Quick Look."
            return
        }
        folderBrowser.close()
        cancelHoverClose()
        previewIsOpen = previewController.showFile(url, relativeTo: drawer.window)
        wirePreviewExternalOpen(for: item)
        drawer.model.actionError = previewIsOpen ? nil : "Couldn't preview this file."
        if !previewIsOpen { resumeHoverClose() }
    }

    private func previewWebsite(_ item: DrawerItem) {
        guard openTabID != nil, let url = item.url, ItemPreviewPolicy.isWebsite(url) else { return }
        activeLaunchRequestID = nil
        folderBrowser.close()
        cancelHoverClose()
        previewIsOpen = previewController.showWebsite(url, relativeTo: drawer.window)
        wirePreviewExternalOpen(for: item)
        drawer.model.actionError = previewIsOpen ? nil : "Couldn't preview this website."
        if !previewIsOpen { resumeHoverClose() }
    }

    private func wirePreviewExternalOpen(for item: DrawerItem) {
        guard previewIsOpen, let session = drawerSessionID else { return }
        previewController.onOpenExternally = { [weak self] url in
            guard let self, self.drawerSessionID == session else { return }
            var opened = item
            if item.kind == .url, item.url != url {
                opened.url = url
                opened.displayName = url.host ?? item.displayName
            }
            self.launchExternally(opened)
        }
    }

    private func openWith(_ item: DrawerItem, application: URL) {
        guard let tabID = openTabID, let sessionID = drawerSessionID else { return }
        let request = DrawerLaunchRequest(tabID: tabID, sessionID: sessionID)
        activeLaunchRequestID = request.requestID
        drawer.model.actionError = nil
        ItemActionService.open(item, withApplicationAt: application) { [weak self] result in
            self?.completeLaunch(result, item: item, request: request)
        }
    }

    private func launchExternally(_ item: DrawerItem) {
        guard let tabID = openTabID, let sessionID = drawerSessionID else { return }
        folderBrowser.close()
        let request = DrawerLaunchRequest(tabID: tabID, sessionID: sessionID)
        activeLaunchRequestID = request.requestID
        drawer.model.actionError = nil
        ItemLauncher.launch(item) { [weak self] result in
            self?.completeLaunch(result.mapError { $0 as Error }, item: item, request: request)
        }
    }

    private func completeLaunch(_ result: Result<URL, Error>, item: DrawerItem, request: DrawerLaunchRequest) {
        let canUpdateDrawer = request.canUpdateDrawer(openTabID: openTabID, sessionID: drawerSessionID,
                                                      requestID: activeLaunchRequestID)
        guard case let .success(url) = result else {
            if canUpdateDrawer, case .failure(let error) = result {
                activeLaunchRequestID = nil
                drawer.model.actionError = "Couldn't open \(item.displayName): \(error.localizedDescription)"
            }
            return
        }
        recordRecent(item, url: url)
        guard canUpdateDrawer else { return }
        activeLaunchRequestID = nil
        let tab = store.tab(id: request.tabID)
        if tab?.behavior.keepOpenAfterLaunch != true {
            closeDrawer(focus: .unchanged)   // the launched target is taking focus
        } else if tab?.kind == .recents {
            refreshOpenDrawer()
        }
    }

    /// Records an opened target into the Recents history. Only the kinds you'd want to
    /// re-open are tracked (apps/files/folders/links/cloud); volumes and the Trash are
    /// skipped. `url` is the target whose launch was confirmed by `ItemLauncher`.
    private func recordRecent(_ item: DrawerItem, url: URL) {
        guard [.application, .file, .folder, .url, .cloud].contains(item.kind) else { return }
        RecentsStore.shared.record(RecentItem(url: url, kind: item.kind, name: item.displayName, date: Date()))
    }

    // MARK: Item rename / icon

    /// Floats a dialog above the drawer panel. The drawer rides at popup-menu level,
    /// so an app-modal alert left at its default level can end up *behind* a large
    /// drawer — invisible, while it blocks every click in the app.
    private func floatAboveDrawer(_ window: NSWindow) {
        window.level = NSWindow.Level(rawValue: preferences.tabWindowLevel.drawerWindowLevel.rawValue + 1)
    }

    /// The strip's Delete. A tab that still holds items asks first. The prompt
    /// activates Top Drawer, so the keyboard goes back to the user's app once it
    /// closes; with a drawer open, closing the drawer hands it back instead.
    private func removeTabAfterConfirming(_ id: UUID) {
        // The store refuses to remove a tab holding locked items, as Settings does;
        // asking first would only end in a confirmed removal that never happens.
        guard let tab = store.tab(id: id), !tab.items.contains(where: \.containsLockedItems) else { return }
        let previousApp = NSWorkspace.shared.frontmostApplication
        let confirmed = TabRemoval.confirm(tab) { alert in
            floatAboveDrawer(alert.window)
            return ModalActivation.runOverDrawer { alert.runModal() }
        }
        if openTabID == nil { ModalActivation.handBackIfIdle(to: previousApp) }
        guard confirmed else { return }
        store.removeTab(id: id)
    }

    /// Renames an item via a small modal prompt, then commits it to the store.
    private func renameItem(_ item: DrawerItem) {
        guard let id = openTabID, !store.isItemEditingLocked(item.id, inTab: id) else { return }
        let alert = NSAlert()
        alert.messageText = "Rename Item"
        alert.informativeText = "Enter a new name for “\(item.displayName)”."
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = item.displayName
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        floatAboveDrawer(alert.window)
        // A text prompt needs key focus; the user's app gets it back when the drawer closes.
        guard ModalActivation.runOverDrawer({ alert.runModal() }) == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        var updated = item
        updated.displayName = name
        store.updateItem(updated, inTab: id)
    }

    /// Lets the user pick an image to use as an item's icon, then stores it as a
    /// bookmark so it survives moves/renames.
    private func changeItemIcon(_ item: DrawerItem) {
        guard let id = openTabID, !store.isItemEditingLocked(item.id, inTab: id) else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image]
        panel.message = "Choose an image to use as this item's icon"

        floatAboveDrawer(panel)
        guard ModalActivation.runOverDrawer({ panel.runModal() }) == .OK, let url = panel.url else { return }
        store.setCustomIconBookmark(BookmarkResolver.makeBookmark(for: url),
                                    forItem: item.id, inTab: id)
    }

    /// Empties the Trash (Trash item context menu) after a confirmation, via Finder
    /// — the only way without Full Disk Access. The user is asked once to allow
    /// controlling Finder; declining (or cancelling) just leaves the Trash as-is.
    private func emptyTrash() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Empty the Trash?"
        // Say how many items are about to go, the way Finder does. (Shares the
        // metadata count's `.DS_Store` caveat — see TrashInspector.)
        let count = trashService.trashCount()
        let what = count > 0 ? "the \(count) item\(count == 1 ? "" : "s")" : "the items"
        alert.informativeText = "This permanently erases \(what) in the Trash. You can’t undo this."
        alert.addButton(withTitle: "Empty Trash")
        alert.addButton(withTitle: "Cancel")
        floatAboveDrawer(alert.window)
        guard ModalActivation.runOverDrawer({ alert.runModal() }) == .alertFirstButtonReturn else { return }
        if trashService.emptyTrash() {
            drawer.model.iconNonce += 1   // re-resolve the Trash icon in place (full → empty)
        }
    }

    /// Clears an item's custom icon (image *and* generated style), restoring its default.
    private func resetItemIcon(_ item: DrawerItem) {
        guard let id = openTabID else { return }
        store.setIconStyle(nil, forItem: item.id, inTab: id)
    }

    /// Opens the generated-icon editor for `item` and stores the result. The drawer
    /// closes first because the editor is an ordinary window (the drawer floats above
    /// normal windows), then reopens when the editor closes unless another drawer has
    /// since opened. A persistent `.items` item keeps its saved style on the item (and
    /// clears any image override); a live item's style is stored on the tab, keyed by
    /// its path.
    private func customizeIcon(_ item: DrawerItem) {
        guard let id = openTabID, let kind = store.tab(id: id)?.kind else { return }
        guard kind != .items || !store.isItemEditingLocked(item.id, inTab: id) else { return }
        let sessionID = UUID()
        let drawerGenerationBeforeEditor = drawerInteractionGeneration
        let expectedDrawerGeneration = drawerGenerationBeforeEditor &+ 1
        iconEditorSessionID = sessionID
        closeDrawer(focus: .unchanged)   // the one generation change this editor session expects
        iconEditor.show(
            itemName: item.displayName,
            initial: item.iconStyle,
            onSave: { [weak self] style in
                guard let self, self.iconEditorSessionID == sessionID else { return }
                if kind == .items {
                    self.store.setIconStyle(style, forItem: item.id, inTab: id)
                } else if let path = item.url?.path {
                    self.store.setIconStyle(style, forItemPath: path, inTab: id)
                }
            },
            onClose: { [weak self] in
                guard let self, self.iconEditorSessionID == sessionID else { return }
                self.iconEditorSessionID = nil
                // A tab opened while the editor was up is now the user's active
                // context, even if it later closed; only our intentional close is allowed.
                guard self.drawerInteractionGeneration == expectedDrawerGeneration,
                      self.openTabID == nil,
                      self.store.tab(id: id) != nil else { return }
                self.openDrawer(id, reason: .click)
            }
        )
    }

    // MARK: Disks (eject)

    /// Whether the open tab shows a live volume listing — the **Disks** tab or a
    /// **Network** tab (whose network shares are ejectable `.disk` items too). Both
    /// must refresh when volumes mount, unmount, rename, or are ejected.
    private var openTabReflectsVolumes: Bool {
        guard let kind = openTabID.flatMap({ store.tab(id: $0) })?.kind else { return false }
        return kind == .disks || kind == .network
    }

    /// Ejects a disk item's volume and refreshes the open Disks/Network drawer so the
    /// volume drops out of the listing at once (the unmount notification is a
    /// belt-and-suspenders refresh if the eject completes asynchronously).
    /// `unmountAndEjectDevice` blocks — a spun-down disk or hung share can take many
    /// seconds — so it runs off the main thread with the same spinner Eject All shows.
    private func ejectDisk(_ item: DrawerItem) {
        drawer.model.ejectingItemIDs.insert(item.id)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            DiskEjector.eject(item)
            DispatchQueue.main.async {
                guard let self else { return }
                self.drawer.model.ejectingItemIDs.remove(item.id)
                if self.openTabReflectsVolumes { self.refreshOpenDrawer() }
            }
        }
    }

    /// Ejects every ejectable volume in the open Disks drawer, showing a per-item
    /// spinner while each unmount runs off the main thread (the call blocks), then
    /// refreshes the listing once they've all completed.
    private func ejectAllDisks() {
        let items = drawer.model.items
        guard !items.isEmpty else { return }
        drawer.model.ejectingItemIDs = Set(items.map(\.id))
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            for item in items { DiskEjector.eject(item) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.drawer.model.ejectingItemIDs = []
                if self.openTabReflectsVolumes { self.refreshOpenDrawer() }
            }
        }
    }

    /// Moves dropped files into `directory`, then shows an Undo toast in the drawer
    /// header that can move them back. The batch runs off the main thread — a
    /// cross-volume `moveItem` is a full copy and must not stall the UI — and any
    /// source that couldn't move is named in the drawer instead of silently staying
    /// put. A no-op (no toast) if nothing actually moved.
    private func moveFilesWithUndo(_ urls: [URL], into directory: URL) {
        let name = directory.lastPathComponent
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = FileMover.movingFiles(urls, into: directory)
            DispatchQueue.main.async {
                guard let self else { return }
                if !result.moves.isEmpty {
                    let moves = result.moves
                    let n = moves.count
                    self.showUndoToast("Moved \(n) item\(n == 1 ? "" : "s") to \(name)") { [weak self] in
                        DispatchQueue.global(qos: .userInitiated).async {
                            FileMover.undo(moves)
                            DispatchQueue.main.async { self?.refreshOpenDrawer() }
                        }
                    }
                }
                if !result.failed.isEmpty {
                    let names = result.failed.map(\.lastPathComponent).joined(separator: ", ")
                    self.drawer.model.actionError = "Couldn't move \(names)."
                }
            }
        }
    }

    /// Shows a transient Undo toast in the open drawer's header, auto-dismissed after
    /// a few seconds (cancelling any previous one).
    private func showUndoToast(_ message: String, action: @escaping () -> Void) {
        undoToastClearItem?.cancel()
        drawer.setUndoToast(DrawerUndo(message: message, action: action))
        let clear = DispatchWorkItem { [weak self] in self?.drawer.setUndoToast(nil) }
        undoToastClearItem = clear
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: clear)
    }

    /// Watches for volumes mounting, unmounting, or being renamed so an open
    /// Disks/Network drawer stays in sync with the live set. (A closed drawer
    /// re-lists when it next opens, so only the open one needs refreshing.)
    private func startVolumeMonitoring() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification,
                     NSWorkspace.didUnmountNotification,
                     NSWorkspace.didRenameVolumeNotification] {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.openTabReflectsVolumes else { return }
                self.refreshOpenDrawer()
            }
            volumeObservers.append(token)
        }
    }

    private func stopVolumeMonitoring() {
        let center = NSWorkspace.shared.notificationCenter
        volumeObservers.forEach { center.removeObserver($0) }
        volumeObservers.removeAll()
    }

    // MARK: Folder live-refresh (FSEvents)

    /// Watches the open folder tab's directory (via a `DispatchSource` on its fd) and
    /// re-lists the drawer when its contents change — so a folder tab updates live,
    /// not only when re-opened. Watches one directory at a time (the open tab's).
    private func updateFolderWatch() {
        guard let id = openTabID, let tab = store.tab(id: id), tab.kind == .folder,
              let url = FolderLister.resolveFolder(tab) else { stopFolderWatch(); return }
        startFolderWatch(url)
    }

    private func startFolderWatch(_ url: URL) {
        if folderWatchPath == url.path { return }   // already watching this directory
        stopFolderWatch()
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .delete, .rename, .extend], queue: .main)
        source.setEventHandler { [weak self] in self?.scheduleFolderRefresh() }
        source.setCancelHandler { close(fd) }
        folderWatch = source
        folderWatchPath = url.path
        source.resume()
    }

    private func stopFolderWatch() {
        folderWatch?.cancel()   // its cancel handler closes the fd
        folderWatch = nil
        folderWatchPath = nil
        pendingFolderRefresh?.cancel()
        pendingFolderRefresh = nil
    }

    /// Keeps the Fresh "just landed" pill dot in sync. While any Fresh tab exists a
    /// 60 s timer re-checks, so the dot lights within a minute of a file arriving and
    /// fades on its own once it's older than `freshRecentWindow`. The check runs only
    /// when the timer is first armed and on its beats — **not** on every reconcile,
    /// which used to mean one landing-zone sweep per store mutation.
    private func updateFreshBadgeTimer() {
        guard store.tabs.contains(where: { $0.kind == .fresh }) else {
            freshBadgeTimer?.invalidate()
            freshBadgeTimer = nil
            freshBadgeSpotlight.cancel()
            freshBadgeSpotlightRecent = false
            freshBadgeScannedRecent = false
            return
        }
        guard freshBadgeTimer == nil else { return }   // armed — the timer drives the re-checks
        refreshFreshBadges()
        let timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.refreshFreshBadges()
        }
        timer.tolerance = 10   // a badge dot doesn't need punctual wakeups
        freshBadgeTimer = timer
    }

    /// Lights every Fresh tab pill's dot when the newest item in the (shared) Fresh
    /// scopes landed within `freshRecentWindow`. Asks **Spotlight** (index-only, so
    /// the default can never trigger a folder-access prompt — unlike a direct
    /// directory scan, see FB1 / PR #61) — and, with the direct-scan opt-in, the
    /// filesystem too (off the main thread), so the dot keeps working where
    /// Spotlight is off or unreliable. One pass covers all Fresh tabs; either
    /// source lights the dot.
    private func refreshFreshBadges() {
        guard store.tabs.contains(where: { $0.kind == .fresh }) else { return }
        let now = Date()
        if preferences.freshDirectScan {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let results = FreshScanner.results(scopes: FreshLister.scopes(),
                                                   limit: FreshLister.limit, now: now)
                let recent = results.contains { now.timeIntervalSince($0.date) <= Self.freshRecentWindow }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.freshBadgeScannedRecent = recent
                    self.applyFreshBadges()
                }
            }
        } else {
            freshBadgeScannedRecent = false   // opt-out mid-flight: a stale scan must not hold the dot
        }
        freshBadgeSpotlight.start(mode: .dateAdded, scopes: FreshLister.scopes(),
                                  limit: FreshLister.limit) { [weak self] results in
            guard let self else { return }
            self.freshBadgeSpotlightRecent = results.contains { now.timeIntervalSince($0.date) <= Self.freshRecentWindow }
            self.applyFreshBadges()
        }
    }

    /// Applies the union of the badge sources to every Fresh tab's pill dot.
    private func applyFreshBadges() {
        let recent = freshBadgeSpotlightRecent || freshBadgeScannedRecent
        for tab in store.tabs where tab.kind == .fresh {
            tabWindows[tab.id]?.model.hasRecentArrival = recent
        }
    }

    /// Watches the home Trash (its fd, via a `DispatchSource`) and bumps the drawer's
    /// icon nonce when it changes, so an open Trash item flips full↔empty and its
    /// count badge updates the instant Finder empties it or something is trashed.
    private func startTrashWatch() {
        guard trashWatch == nil,
              let trash = try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask,
                                                       appropriateFor: nil, create: false) else { return }
        let fd = open(trash.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .delete, .rename], queue: .main)
        source.setEventHandler { [weak self] in self?.scheduleTrashRefresh() }
        source.setCancelHandler { close(fd) }
        trashWatch = source
        source.resume()
    }

    /// Coalesces a burst of Trash directory events (a batch delete streams many)
    /// into one icon-nonce bump — the same debounce the folder watch uses. Every
    /// bump re-runs item icon resolution, so raw event streams were re-resolving
    /// the whole open drawer once per trashed file. Skipped while the drawer is
    /// hidden: `hide()` clears the items and every reopen rebuilds the cells (and
    /// re-resolves their icons) anyway.
    private func scheduleTrashRefresh() {
        pendingTrashRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.drawer.isVisible else { return }
            self.drawer.model.iconNonce += 1
        }
        pendingTrashRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    /// Coalesces a burst of directory-change events into a single re-list.
    private func scheduleFolderRefresh() {
        pendingFolderRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let id = self.openTabID, self.store.tab(id: id)?.kind == .folder else { return }
            self.refreshOpenDrawer()
        }
        pendingFolderRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    // MARK: Spotlight live-refresh (Fresh tab & system Recents source)

    /// Starts (or restarts) the Spotlight lookup backing the open drawer when it's a
    /// **Fresh** tab or a **Recents** tab whose source includes the system; otherwise
    /// stops any running query. Results fill the drawer asynchronously via
    /// `applySpotlightResult`. The async sibling of `updateFolderWatch`.
    private func updateSpotlightWatch() {
        guard let id = openTabID,
              let tab = store.tab(id: id),
              let key = SpotlightWatchKey(tab: tab, preferences: preferences) else { stopSpotlightWatch(); return }
        guard spotlightWatchKey != key else { return }
        spotlight.cancel()
        freshScan.cancel()
        completedSpotlightResult = nil
        spotlightWatchKey = key

        switch key.configuration {
        case .fresh(let directScan):
            // Spotlight-only by default: reading the index can never trigger a
            // folder-access (TCC) prompt, unlike a direct scan of ~/Downloads & co.
            // (FB1 / PR #61). With the direct-scan opt-in — whose toggle owns those
            // prompts — the landing zones are also read straight from the
            // filesystem off-main. Show scanned items before waiting for Spotlight,
            // then merge the index's deeper hits through the same guarded pipeline.
            if directScan {
                freshScan.load({
                    let hits = FreshScanner.results(scopes: FreshLister.scopes(), limit: FreshLister.limit)
                    return (hits, FreshLister.items(from: hits))
                }) { [weak self] scanned in
                    guard let self, self.spotlightWatchKey == key else { return }
                    self.applySpotlightResult(.fresh(scanned.items), for: key)
                    self.startFreshSpotlight(for: key, scanned: scanned.hits)
                }
            } else {
                startFreshSpotlight(for: key, scanned: [])
            }
        case .recents:
            let home = FileManager.default.homeDirectoryForCurrentUser
            spotlight.start(mode: .lastUsed, scopes: [home], limit: RecentsStore.limit) { [weak self] results in
                let system = results.map { RecentItem(spotlight: $0) }
                self?.applySpotlightResult(.recents(system), for: key)
            }
        }
    }

    private func startFreshSpotlight(for key: SpotlightWatchKey, scanned: [RecentFileHit]) {
        guard spotlightWatchKey == key else { return }
        spotlight.start(mode: .dateAdded, scopes: FreshLister.scopes(), limit: FreshLister.limit) { [weak self] results in
            self?.applySpotlightResult(.fresh(FreshLister.items(from: FreshLister.merge(scanned, results))), for: key)
        }
    }

    private func stopSpotlightWatch() {
        freshScan.cancel()
        spotlight.cancel()
        spotlightWatchKey = nil
        completedSpotlightResult = nil
    }

    /// Materializes source-stable query results using the current Top Drawer history.
    /// Keeping history out of the cache means launches appear immediately and Clear
    /// cannot resurrect records captured by an earlier `.both` completion.
    private func spotlightItems(from result: SpotlightWatchResult,
                                for key: SpotlightWatchKey) -> [DrawerItem]? {
        switch (key.configuration, result) {
        case (.fresh, .fresh(let items)):
            return items
        case (.recents(let source), .recents(let system)):
            let history = source.includesMacDring ? RecentsStore.shared.items : []
            let merged = RecentsStore.deduplicatedByURL(history + system, limit: RecentsStore.limit)
            return RecentsLister.items(from: merged)
        default:
            return nil
        }
    }

    /// Applies an async live listing to the open drawer — only if the same tab and
    /// Spotlight configuration are still current — re-applying its per-target icon
    /// overrides and re-seating the riding tab onto the (possibly resized) drawer.
    private func applySpotlightResult(_ result: SpotlightWatchResult, for key: SpotlightWatchKey) {
        let id = key.tabID
        guard spotlightWatchKey == key,
              openTabID == id,
              tabWindows[id] != nil,
              let tab = store.tab(id: id),
              SpotlightWatchKey(tab: tab, preferences: preferences) == key,
              let items = spotlightItems(from: result, for: key) else { return }
        completedSpotlightResult = (key, result)
        drawer.updateLiveItems(items.applyingIconStyles(from: tab.iconStyles))
    }

    // MARK: Running-app indicator

    /// Tracks the set of running apps' bundle IDs so application items show a live
    /// "running" dot, updating as apps launch and quit.
    private func startRunningAppMonitoring() {
        refreshRunningApps()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification,
                     NSWorkspace.didTerminateApplicationNotification] {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.refreshRunningApps()
            }
            runningAppObservers.append(token)
        }
    }

    private func refreshRunningApps() {
        drawer.model.runningBundleIDs = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
    }

    private func stopRunningAppMonitoring() {
        let center = NSWorkspace.shared.notificationCenter
        runningAppObservers.forEach { center.removeObserver($0) }
        runningAppObservers.removeAll()
    }

    // MARK: Dismissal monitoring

    private func startMonitoring() {
        stopMonitoring()
        // Mouse-down in another app closes the drawer (unless the tab is pinned).
        // Global *mouse* monitors need no permission; we only watch keys locally.
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            guard let self else { return }
            DispatchQueue.main.async {
                // The click is already handing focus to the app it landed in.
                guard let id = self.openTabID, let tab = self.store.tab(id: id) else {
                    self.closeDrawer(focus: .unchanged)
                    return
                }
                if self.effectiveBehavior(tab).autoHide { self.closeDrawer(focus: .unchanged) }
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self else { return event }
            // Don't steal keys while a modal is up (the rename / Empty-Trash alerts, an
            // open panel) — they own their own text field and Esc/Return — or from one
            // of the app's ordinary titled windows (Settings / New Tab). The borderless
            // drawer/tab panels are neither modal nor `.titled`.
            if NSApp.modalWindow != nil { return event }
            if let key = NSApp.keyWindow, key.styleMask.contains(.titled) { return event }
            return self.handleDrawerKey(event)
        }
        // A drawer stays open across an app switch (⌘-Tab is no click), so follow the
        // user to the app they activate: that is where the keyboard belongs once the
        // drawer closes. Top Drawer's own activation (a prompt, a pop-up) is skipped.
        appActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, self.openTabID != nil,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            self.handBackApp = app
        }
    }

    /// Routes a key for the open drawer: Esc closes (or clears an active filter first);
    /// while **type-to-find** is active, Up/Down move the result selection and Return
    /// launches it. Character input goes to the focused filter field directly — the
    /// monitor only swallows the navigation keys. Returns `nil` to swallow a handled
    /// key, else the event passes on.
    private func handleDrawerKey(_ event: NSEvent) -> NSEvent? {
        let model = drawer.model
        guard event.window === drawer.window else { return event }
        // While an input method is composing marked text (CJK, accent pickers, etc.),
        // Return and arrows belong to the text system, not drawer result navigation.
        if (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true {
            return event
        }
        guard !model.isEditingGroupName else { return event }
        // Match the physical bracket keys, not the characters they produce: on layouts
        // where [ and ] need Option (German, French…), a character match makes ⌘[
        // unreachable because .option then shows up in the modifier mask. ⇧⌘[ / ⇧⌘]
        // also cycle — browsers use them for previous/next tab. Only the four chord
        // modifiers count: Caps Lock, Fn and the keypad flag are noise here.
        let cyclingModifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if model.kind != .notes, cyclingModifiers == .command || cyclingModifiers == [.command, .shift],
           let id = openTabID {
            switch event.keyCode {
            case UInt16(kVK_ANSI_LeftBracket):
                cycleTab(from: id, direction: .previous)
                return nil
            case UInt16(kVK_ANSI_RightBracket):
                cycleTab(from: id, direction: .next)
                return nil
            default:
                break
            }
        }
        // A keystroke outside the filter field — a drawer too small to show one, or a
        // click took focus from it — starts or continues type-to-find instead of beeping.
        // `isSearching` is read before the keystroke is appended: a leading Space stays
        // Quick Look, while a Space after typing has begun is part of the query.
        if model.kind != .notes, !(NSApp.keyWindow?.firstResponder is NSText) {
            let hasShortcutModifier = !event.modifierFlags.intersection([.command, .option, .control]).isEmpty
            // Only a plain Backspace edits the query: a Delete key event carrying fn means
            // forward delete, which a query edited from its end has no use for.
            let isPlainBackspace = event.keyCode == UInt16(kVK_Delete)
                && event.modifierFlags.intersection([.command, .option, .control, .function]).isEmpty
            if isPlainBackspace, model.deleteBackwardInTypeToFind() {
                return nil
            }
            if let text = DrawerSearch.typeToFindText(event.characters, hasShortcutModifier: hasShortcutModifier,
                                                      isSearching: model.isSearching),
               model.continueTypeToFind(text) {
                return nil
            }
        }
        guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return event }
        // The filter field (a focused text field) handles character input and Delete
        // itself; the monitor only swallows the keys that drive result navigation so
        // they don't move the text cursor instead.
        switch event.keyCode {
        case UInt16(kVK_Escape):
            if previewIsOpen {
                previewController.close()
            } else if folderBrowser.isShown {
                folderBrowser.close()
            } else if model.isSearching {
                model.clearSearch()
            } else if model.openGroupID != nil {
                model.openGroupID = nil
            } else {
                closeDrawer()
            }
            return nil
        case UInt16(kVK_DownArrow), UInt16(kVK_UpArrow):
            guard model.kind != .notes else { return event }
            model.moveSelection(event.keyCode == UInt16(kVK_DownArrow) ? .down : .up)
            return nil
        case UInt16(kVK_LeftArrow), UInt16(kVK_RightArrow):
            guard model.kind != .notes, !model.isSearching else { return event }
            model.moveSelection(event.keyCode == UInt16(kVK_RightArrow) ? .right : .left)
            return nil
        case UInt16(kVK_Return), UInt16(kVK_ANSI_KeypadEnter):
            guard model.kind != .notes else { return event }
            model.launchSelection()
            return nil
        case UInt16(kVK_Space):
            // While a filter is active the search field owns Space (it may be part
            // of the query); otherwise Space previews the selection, falling back
            // to the top result when nothing is selected yet.
            guard model.kind != .notes, model.kind != .clipboard,
                  !model.isSearching else { return event }
            // Only consume Space when something actually previewed; a drawer
            // whose top item has no preview leaves the key to the app.
            return model.previewSelection() ? nil : event
        default:
            return event
        }
    }

    private func stopMonitoring() {
        if let m = globalClickMonitor { NSEvent.removeMonitor(m); globalClickMonitor = nil }
        if let m = localKeyMonitor { NSEvent.removeMonitor(m); localKeyMonitor = nil }
        if let o = appActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(o)
            appActivationObserver = nil
        }
    }

    // MARK: Lifecycle

    /// Persists immediately and tears down all windows/hotkeys (called on quit).
    func saveAndTeardown() {
        previewController.close()
        folderBrowser.close()
        cancelHoverClose()
        drawer.finishResize()
        store.saveNow()
        stopMonitoring()
        stopRevealMonitoring()
        stopVolumeMonitoring()
        stopFolderWatch()
        stopRunningAppMonitoring()
        clipboardMonitor.stop(reason: .quit)
        freshBadgeTimer?.invalidate()
        freshBadgeTimer = nil
        freshBadgeSpotlight.cancel()
        stopSpotlightWatch()
        drawer.hide(duration: 0)     // instant on quit, no animation
        openTabID = nil
        drawerSessionID = nil
        activeLaunchRequestID = nil
        for (_, wc) in tabWindows { wc.close() }
        tabWindows.removeAll()
        for (_, entry) in hotkeys { hotkeyRegistrar.unregister(entry.token) }
        hotkeys.removeAll()
    }

    // MARK: Notes editor flush

    /// Set while a quit is waiting for the notes editor's last edit.
    private var notesFlushCompletion: (() -> Void)?
    private var notesFlushTimeout: Timer?

    /// True when a quit should wait for the notes editor: an edit may still be inside
    /// its coalescing window, and losing the last keystrokes of a note because the
    /// app was quit a moment later is not acceptable.
    var hasPendingNoteEditor: Bool { drawer.model.requestNotesFlush != nil }

    /// Asks the open notes editor to report a pending edit and calls `completion` when
    /// it has been persisted, or after `timeout` if the editor never answers (a wedged
    /// web view must not hold the quit hostage). With no notes editor open this calls
    /// back immediately.
    func flushNotesForTermination(timeout: TimeInterval = 0.3, completion: @escaping () -> Void) {
        guard let request = drawer.model.requestNotesFlush else {
            completion()
            return
        }
        notesFlushCompletion = completion
        notesFlushTimeout?.invalidate()
        notesFlushTimeout = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
            self?.finishNotesFlush()
        }
        request()
    }

    /// Called when the flushed edit lands (or the wait times out); idempotent, so the
    /// two paths cannot both run the completion.
    private func finishNotesFlush() {
        notesFlushTimeout?.invalidate()
        notesFlushTimeout = nil
        let completion = notesFlushCompletion
        notesFlushCompletion = nil
        completion?()
    }
}
