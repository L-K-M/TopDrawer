import AppKit
import SwiftUI

/// The drawer's hosting view, which also serves as the AppKit **drag destination**
/// for file drops. SwiftUI's `.onDrop` is unreliable inside this borderless panel
/// (especially nested in a `ScrollView`) and gives no hovered location — the same
/// reason reordering uses a `DragGesture` instead. So drops are handled here at the
/// AppKit level: the drag location is mapped to an identity-aware target via
/// `model.externalDropTargetFrames` (reported by the displayed SwiftUI content in
/// this view's coordinate space) and routed through `model.onDropFiles`. Also accepts
/// the first mouse click while non-key.
/// The source of drag-out sessions started from the drawer. A separate object
/// because NSHostingView's own `NSDraggingSource` methods are public but not open,
/// so the hosting view can't override them.
private final class DrawerDragOutSource: NSObject, NSDraggingSource {
    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        // Copy out, as dragging from Finder does. Nothing inside Top Drawer takes the
        // drag: dropping it on a folder item in a drawer would move the file itself.
        context == .outsideApplication ? .copy : []
    }
}

private final class DrawerHostingView: NSHostingView<DrawerView> {
    /// Wired by the controller right after construction (the same model the
    /// SwiftUI `DrawerView` observes), used to read target frames + the tab kind and
    /// to route drops. The controller also calls `registerForDraggedTypes`.
    var model: DrawerModel?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The displayed target under a window-space drag `location` (nearest if none
    /// contains it). Converts to this view's top-left coordinate space to match the
    /// frames SwiftUI reports into `model.externalDropTargetFrames`.
    private func target(at location: NSPoint, _ model: DrawerModel) -> ExternalDropTarget? {
        var p = convert(location, from: nil)            // window → this view
        if !isFlipped { p.y = bounds.height - p.y }      // normalize to top-left (SwiftUI)
        let point = CGPoint(x: p.x, y: p.y)
        let frames = model.externalDropTargetFrames
        guard !frames.isEmpty else { return nil }
        if let hit = frames.first(where: { $0.value.contains(point) })?.key { return hit }
        // Only snap to the nearest target when within (or just outside) the content;
        // a drop on the header/margins returns nil (generic add to the tab),
        // so it can't accidentally land "inside" the nearest folder.
        let grid = frames.values.reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -24, dy: -24)
        guard grid.contains(point) else { return nil }
        return frames.min { sqDist($0.value, point) < sqDist($1.value, point) }?.key
    }

    private func sqDist(_ r: CGRect, _ p: CGPoint) -> CGFloat {
        let dx = p.x - r.midX, dy = p.y - r.midY
        return dx * dx + dy * dy
    }

    /// The model iff this drag is acceptable here (items/folder tab + has file URLs
    /// or web links). Other tab kinds take no drops. A folder tab whose directory
    /// is unset or unresolvable takes none either — advertising a copy drop that
    /// `handleFileDrop` would then silently swallow is worse than refusing it.
    private func droppableModel(_ sender: NSDraggingInfo) -> DrawerModel? {
        guard let model, model.kind == .items || model.kind == .folder,
              !(model.kind == .folder && model.folderURL == nil),
              sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self],
                                                      options: pasteboardOptions(for: model))
        else { return nil }
        return model
    }

    /// Folder drawers file dropped items into the mirrored directory, so accepting
    /// browser URLs would show a valid drop and then do nothing. Items drawers can
    /// still accept both file URLs and web links because they create launcher items.
    private func pasteboardOptions(for model: DrawerModel) -> [NSPasteboard.ReadingOptionKey: Any] {
        [.urlReadingFileURLsOnly: model.kind == .folder]
    }

    /// Hands `item` to the system as a real dragging session — drag-out to Finder,
    /// Mail, an upload dialog… The SwiftUI reorder gesture calls this once a drag
    /// wanders out of the drawer's content. Returns false when the item has no
    /// resolvable URL or there is no live mouse event to attach the session to, so
    /// the caller can fall back to plain reordering.
    func startExternalDrag(of item: DrawerItem) -> Bool {
        guard let url = BookmarkResolver.url(for: item),
              let event = NSApp.currentEvent,
              event.type == .leftMouseDragged || event.type == .leftMouseDown else { return false }
        let draggingItem = NSDraggingItem(pasteboardWriter: url as NSURL)
        let point = convert(event.locationInWindow, from: nil)
        let size = NSSize(width: 32, height: 32)
        draggingItem.setDraggingFrame(NSRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                             width: size.width, height: size.height),
                                      contents: ItemView.resolveIcon(item))
        beginDraggingSession(with: [draggingItem], event: event, source: dragOutSource)
        return true
    }

    private let dragOutSource = DrawerDragOutSource()

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { updateDrag(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { updateDrag(sender) }

    private func destination(_ sender: NSDraggingInfo) -> (DrawerModel, ExternalDropTarget?, NSDragOperation)? {
        guard let model = droppableModel(sender) else { return nil }
        let target = target(at: sender.draggingLocation, model)
        let item = model.item(forExternalDropTarget: target)
        let mask = sender.draggingSourceOperationMask
        let files = sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self],
                                                            options: [.urlReadingFileURLsOnly: true])
        guard let operation = DrawerDropOperation.resolve(tab: model.kind, item: item?.kind, hasFiles: files,
                                                          allowsCopy: mask.contains(.copy),
                                                          allowsMove: mask.contains(.move)) else { return nil }
        return (model, target, operation == .move ? .move : .copy)
    }

    private func updateDrag(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let (model, target, operation) = destination(sender) else {
            if model?.fileDropTarget != nil { model?.fileDropTarget = nil }
            if model?.isDropTargeted == true { model?.isDropTargeted = false }
            return []
        }
        // Avoid invalidating the drawer on every mouse movement.
        if model.fileDropTarget != target { model.fileDropTarget = target }
        // Whole-drawer highlight: even over the header/margins (no target under
        // the cursor) the drag is acceptable — releasing adds to the tab — and
        // the outline brightening is the only feedback saying so.
        if !model.isDropTargeted { model.isDropTargeted = true }
        return operation
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        model?.fileDropTarget = nil
        model?.isDropTargeted = false
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        model?.fileDropTarget = nil
        model?.isDropTargeted = false
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        destination(sender) != nil
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let (model, target, operation) = destination(sender) else { return false }
        let urls = (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                          options: pasteboardOptions(for: model)) as? [URL]) ?? []
        model.fileDropTarget = nil
        model.isDropTargeted = false
        guard !urls.isEmpty, let drop = model.onDropFiles else { return false }
        if operation == .move && !urls.allSatisfy(\.isFileURL) { return false }
        drop(urls, target)   // routed by TabController (open-with / move-in / add)
        return true
    }
}

/// A borderless panel that is still allowed to become key. Becoming key (while
/// staying a non-activating panel, so the *app* never activates) is what lets
/// SwiftUI drag-to-reorder and the Esc key work inside the drawer.
private final class KeyableDrawerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// Owns the single shared drawer panel, positions it adjacent to whichever tab
/// is open (growing away from the edge), and sizes it to content or a notes resize.
/// Non-activating so it never steals focus from the user's frontmost app.
final class DrawerWindowController {

    let model = DrawerModel()
    private let preferences: Preferences
    private let readListing: (Tab) -> DrawerListing
    private let listing = BackgroundListing<DrawerListing>()
    private var listingTab: Tab?
    /// The last completed listing per tab, used to seed a reopened drawer so it
    /// appears at its real size with its last-known contents while the background
    /// read revalidates them. Without it every Folder/Disks/Network/Cloud drawer
    /// opened empty and jumped to its real size once the read landed.
    private var lastListings: [UUID: RememberedListing] = [:]
    /// Orders `lastListings` entries by when they were stored.
    private var lastListingStamp = 0
    /// Bounds `lastListings` (a few hundred items per entry). Past it the entry
    /// stored longest ago is dropped; reopening that tab just reads it again.
    static let lastListingLimit = 32
    private let panel: NSPanel
    private let hostingView: DrawerHostingView
    private let resizeView: NotesDrawerResizeView

    var onFrameChanged: ((CGRect) -> Void)?
    var onNotesSizeChanged: ((NotesDrawerSize, UUID) -> Void)?
    var onResizeEnded: (() -> Void)?

    private struct ResizeSession {
        let documentID: UUID
        let handle: NotesDrawerResize.Handle
        let initialMouse: CGPoint
        let initialFrame: CGRect
        let originalSize: NotesDrawerSize?
        let visibleFrame: CGRect
    }
    private var resizeSession: ResizeSession?
    private var notesDrawerSize: NotesDrawerSize?
    private var isOpening = false
    private var presentationGeneration: UInt = 0
    var isResizing: Bool { resizeSession != nil }

    private(set) var isVisible = false
    /// The drawer's fully-open (flush-to-edge) frame for the current tab. The tab
    /// is positioned against this, and the slide animation runs to/from it.
    private(set) var openFrame: CGRect = .zero
    private var currentEdge: Edge = .right
    private var currentScreen: NSScreen?
    private var currentTabFrame: CGRect = .zero

    init(preferences: Preferences, readListing: @escaping (Tab) -> DrawerListing = DrawerListing.read) {
        self.preferences = preferences
        self.readListing = readListing

        let hosting = DrawerHostingView(rootView: DrawerView(model: model, preferences: preferences))
        hosting.model = model
        model.onDragOutItem = { [weak hosting] item in hosting?.startExternalDrag(of: item) ?? false }
        hosting.registerForDraggedTypes([.fileURL, .URL])
        hosting.translatesAutoresizingMaskIntoConstraints = true
        hosting.autoresizingMask = [.width, .height]
        self.hostingView = hosting

        let panel = KeyableDrawerPanel(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 300),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.level = preferences.tabWindowLevel.drawerWindowLevel   // above its tab, within the chosen mode
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]

        let container = NSView(frame: panel.frame)
        container.autoresizesSubviews = true
        hosting.frame = container.bounds
        container.addSubview(hosting)
        let resizeView = NotesDrawerResizeView(frame: container.bounds)
        resizeView.autoresizingMask = [.width, .height]
        resizeView.isHidden = true
        container.addSubview(resizeView)
        self.resizeView = resizeView
        panel.contentView = container
        self.panel = panel
        resizeView.onEvent = { [weak self] event in self?.handleResize(event) }
    }

    /// The drawer's window — used by the controller to test click-outside hits.
    var window: NSWindow { panel }
    var frame: CGRect { panel.frame }

    func browseFolder(_ item: DrawerItem, using browser: FolderBrowserController,
                      onLaunch: @escaping (DrawerItem) -> Void,
                      onReveal: @escaping (DrawerItem) -> Void,
                      onPreview: @escaping (DrawerItem) -> Void) {
        let reported = model.externalDropTargetFrames.first { target, _ in
            if case .occupiedItem(let id, _) = target { return id == item.id }
            return false
        }?.value
        var rect = reported ?? CGRect(x: hostingView.bounds.midX, y: hostingView.bounds.midY, width: 1, height: 1)
        if !hostingView.isFlipped { rect.origin.y = hostingView.bounds.height - rect.maxY }
        browser.show(item, relativeTo: rect, of: hostingView,
                     preferredEdge: FolderBrowserController.preferredPopoverEdge(for: currentEdge,
                                                                                isFlippedView: hostingView.isFlipped),
                     onLaunch: onLaunch, onReveal: onReveal, onPreview: onPreview)
    }

    // MARK: Presentation

    /// How far the drawer nudges (inward) while fading in/out.
    private static let nudge: CGFloat = 22

    /// Shows the drawer for `tab` over `duration` seconds (0 = instant) with a fade
    /// + small inward slide. The slide stays on the drawer's own screen, so it
    /// never bleeds onto an adjacent display at a shared edge. `reason` defaults to a
    /// deliberate open; `TabController` always passes the real one.
    func show(tab: Tab, tabFrame: CGRect, edge: Edge, on screen: NSScreen, duration: TimeInterval,
              reason: DrawerOpenReason = .click) {
        finishResize()
        presentationGeneration &+= 1
        let generation = presentationGeneration
        isOpening = duration > 0
        panel.level = preferences.tabWindowLevel.drawerWindowLevel
        apply(tab: tab)
        model.openTakesKeyFocus = reason.takesKeyFocus
        model.clearSearch()   // each open starts unfiltered
        model.openGroupID = nil   // …and at the top level, not inside a group
        model.edge = edge
        currentEdge = edge
        currentScreen = screen
        currentTabFrame = tabFrame
        resizeView.edge = edge
        openFrame = computeOpenFrame(in: screen.visibleFrame)

        if duration > 0 {
            panel.setFrame(EdgeLayout.nudgedDrawerFrame(edge: edge, openFrame: openFrame, by: Self.nudge), display: false)
            panel.alphaValue = 0
            present(over: screen, reason: reason)
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(openFrame, display: true)
                panel.animator().alphaValue = 1
            }, completionHandler: { [weak self] in
                guard let self, self.isVisible, self.presentationGeneration == generation else { return }
                self.isOpening = false
                self.resizeView.isHidden = self.model.kind != .notes
                self.resizeToLiveItems()
            })
        } else {
            panel.alphaValue = 1
            panel.setFrame(openFrame, display: true)
            present(over: screen, reason: reason)
        }
        isVisible = true
    }

    /// Orders the drawer to the front of its level without activating the app, then
    /// takes key focus so its filter field, drag-to-reorder, and Esc work with no
    /// prior click — **except** when opening over another app's native full-screen
    /// Space, where the drawer stays non-key (becoming key there would bind this
    /// non-activating panel to our own (hidden) desktop Space and drop the drawer off
    /// the visible full-screen Space), and **except** for hover/spring-load opens,
    /// which stay pointer-only (see `DrawerOpenReason`). Over full-screen the drawer
    /// is still mouse-interactive (the hosting view accepts the first mouse), with
    /// keyboard focus arriving on the first click into it. The choice is made
    /// once, at open — the only moment the stranding bites — and is not re-evaluated
    /// if the foreground Space or full-screen state changes while the drawer stays
    /// open. See `ForeignFullScreen`.
    private func present(over screen: NSScreen, reason: DrawerOpenReason) {
        panel.orderFrontRegardless()
        if reason.takesKeyFocus, !ForeignFullScreen.covers(screen) { panel.makeKey() }
    }

    /// Refreshes content for the currently shown tab (e.g. after a drop / reorder)
    /// and re-positions instantly (no animation). Live note text is preserved: a
    /// refresh can be triggered by an *unrelated* reconcile (a screen or preference
    /// change, or a mutation to another tab) while the user is typing, and the model
    /// is the freshest source for an open notes drawer — overwriting it would reset
    /// the editor's selection / in-flight input. See BACKLOG.md's legacy ID index (B7).
    func refresh(tab: Tab, tabFrame: CGRect, edge: Edge, on screen: NSScreen) {
        guard isVisible else { return }
        var refreshedTab = tab
        if let session = resizeSession,
           session.documentID != tab.id || edge != currentEdge || tabFrame != currentTabFrame
               || screen.visibleFrame != session.visibleFrame {
            // Finish against the old geometry before changing displays or placement.
            finishResize()
            if session.documentID == tab.id { refreshedTab.notesSize = notesDrawerSize }
        }
        apply(tab: refreshedTab, preserveLiveNotes: true)
        model.edge = edge
        currentEdge = edge
        currentScreen = screen
        currentTabFrame = tabFrame
        resizeView.edge = edge
        openFrame = computeOpenFrame(in: screen.visibleFrame)
        panel.setFrame(openFrame, display: true)
    }

    /// Replaces the open drawer's items with an asynchronously-gathered live listing
    /// (Spotlight: the Fresh tab and the system Recents source) and resizes the panel
    /// to fit — **without** re-running `apply` (which would re-issue the query). Called
    /// by `TabController` when a query finishes; the controller re-seats the riding tab.
    func updateLiveItems(_ items: [DrawerItem]) {
        guard isVisible else { return }
        model.isLoadingListing = false
        model.items = items
        if model.kind == .fresh { model.sparklingItemIDs = sparkleIDs(for: items) }
        resizeToLiveItems()
    }

    private func resizeToLiveItems() {
        guard let screen = currentScreen, !isResizing, !isOpening else { return }
        openFrame = computeOpenFrame(in: screen.visibleFrame)
        panel.setFrame(openFrame, display: true)
        onFrameChanged?(openFrame)
    }

    private func gatherListing(for tab: Tab) {
        model.isLoadingListing = true
        let read = readListing
        listing.load({ read(tab) }) { [weak self] result in
            // show marks the panel visible in the same main-thread turn as apply.
            guard let self, self.isVisible else { return }
            self.rememberListing(result, for: tab)
            self.model.itemsTruncated = result.truncated
            self.model.listingError = result.errorMessage
            self.model.folderURL = result.folderURL
            self.updateLiveItems(result.items.applyingIconStyles(from: tab.iconStyles))
        }
    }

    /// What decides a filesystem tab's listing. A remembered listing is reused only
    /// while every input still matches, so a re-pointed folder, a new sort, or a
    /// hidden-files toggle never shows the old contents.
    private struct ListingKey: Equatable {
        let kind: TabKind
        let folderURL: URL?
        let folderBookmark: Data?
        let folderSort: FolderSort
        let folderShowsHidden: Bool

        init(_ tab: Tab) {
            kind = tab.kind
            folderURL = tab.folderURL
            folderBookmark = tab.folderBookmark
            folderSort = tab.folderSort
            folderShowsHidden = tab.folderShowsHidden
        }
    }

    private struct RememberedListing {
        let key: ListingKey
        let listing: DrawerListing
        let stamp: Int
    }

    private func rememberListing(_ result: DrawerListing, for tab: Tab) {
        if lastListings[tab.id] == nil, lastListings.count >= Self.lastListingLimit,
           let oldest = lastListings.min(by: { $0.value.stamp < $1.value.stamp })?.key {
            lastListings[oldest] = nil
        }
        lastListingStamp &+= 1
        lastListings[tab.id] = RememberedListing(key: ListingKey(tab), listing: result, stamp: lastListingStamp)
    }

    private func rememberedListing(for tab: Tab) -> DrawerListing? {
        guard let remembered = lastListings[tab.id], remembered.key == ListingKey(tab) else { return nil }
        return remembered.listing
    }

    /// Shows or clears the undo toast, inside `withAnimation` so the banner's
    /// declared move-and-fade transition actually plays (a bare `@Published` write
    /// from AppKit code pops it in with no animation).
    func setUndoToast(_ toast: DrawerUndo?) {
        withAnimation(.easeOut(duration: 0.2)) { model.undoToast = toast }
    }

    /// Hides the drawer over `duration` seconds with a fade + small inward slide.
    func hide(duration: TimeInterval) {
        guard isVisible else { return }
        finishResize()
        listing.cancel()
        model.isLoadingListing = false
        presentationGeneration &+= 1
        isOpening = false
        resizeView.isHidden = true
        isVisible = false
        // Ask the notes editor for any edit still in its debounce window before the
        // panel goes away. `visibilitychange` is not dependable here: the web view is
        // hidden, not navigated, and the drawer may be closed a few milliseconds after
        // a keystroke.
        model.requestNotesFlush?()
        guard duration > 0 else {
            panel.orderOut(nil)
            panel.alphaValue = 1
            model.items = []
            model.clearSearch()
            model.undoToast = nil
            model.ejectingItemIDs = []
            return
        }
        let end = EdgeLayout.nudgedDrawerFrame(edge: currentEdge, openFrame: openFrame, by: Self.nudge)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().setFrame(end, display: true)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            // Skip if a new open happened during the close animation.
            guard let self, !self.isVisible else { return }
            self.panel.orderOut(nil)
            self.panel.alphaValue = 1   // reset while hidden, ready for next open
            self.model.items = []
            self.model.clearSearch()
            self.model.undoToast = nil
            self.model.ejectingItemIDs = []
        })
    }

    /// Loads `tab` into the model. When `preserveLiveNotes` is true (a refresh of an
    /// already-open drawer), a notes tab's live `model.notes` is left untouched so a
    /// background reconcile can't clobber what the user is typing.
    /// A Fresh item counts as "just landed" (and gets a sparkle) when its Date Added
    /// is within this window of now.
    private static let sparkleWindow: TimeInterval = 300

    /// The IDs of `items` that landed within `sparkleWindow` of now — for the Fresh
    /// tab's arrival sparkle.
    private func sparkleIDs(for items: [DrawerItem], now: Date = Date()) -> Set<UUID> {
        Set(items.filter { ($0.date.map { now.timeIntervalSince($0) } ?? .infinity) <= Self.sparkleWindow }
            .map(\.id))
    }

    private func apply(tab: Tab, preserveLiveNotes: Bool = false) {
        listing.cancel()
        model.isLoadingListing = false
        // Keep a refresh usable, but never show another folder's items or drop target.
        let preservesListing = preserveLiveNotes && listingTab?.id == tab.id && listingTab?.kind == tab.kind
            && listingTab?.folderURL == tab.folderURL && listingTab?.folderBookmark == tab.folderBookmark
        listingTab = tab
        model.fileDropTarget = nil
        model.isDropTargeted = false
        model.externalDropTargetFrames = [:]
        if !preservesListing {
            model.listingError = nil
            model.itemsTruncated = false
            model.folderURL = nil
        }
        model.sparklingItemIDs = []
        if !preserveLiveNotes {
            // A fresh open (or a switch to another tab) must not inherit the previous
            // drawer session's transients: its undo toast — whose Undo would act on
            // another tab's files — or its in-flight eject spinners. A refresh of the
            // already-open tab (`preserveLiveNotes`) keeps both: the toast belongs to
            // this session, and Eject All refreshes the listing mid-flight.
            model.undoToast = nil
            model.ejectingItemIDs = []
        }
        model.title = tab.title
        model.colorHex = tab.colorHex
        model.appearance = tab.appearance
        model.columns = max(1, tab.gridColumns)
        model.rows = max(1, tab.gridRows)
        model.locked = tab.locked
        model.kind = tab.kind
        resizeView.isHidden = tab.kind != .notes || isOpening
        if !isResizing { notesDrawerSize = tab.notesSize }
        model.layout = tab.layout
        model.canClearRecents = tab.kind == .recents
            && tab.recentsSource.includesMacDring
            && !RecentsStore.shared.items.isEmpty
        // Like the undo toast, a clipboard error belongs to this drawer session.
        if !preserveLiveNotes { model.clipboardError = nil; model.actionError = nil }
        switch tab.kind {
        case .items:
            model.items = tab.items
            model.notes = ""
            model.folderURL = nil
        case .folder, .disks, .network, .cloud:
            if !preservesListing {
                // Seed from the last completed read of this tab (if its inputs are
                // unchanged) so the drawer opens at its real size; the read below
                // replaces it within moments.
                let remembered = rememberedListing(for: tab)
                model.items = remembered?.items.applyingIconStyles(from: tab.iconStyles) ?? []
                model.itemsTruncated = remembered?.truncated ?? false
                model.folderURL = remembered?.folderURL
                // A remembered read failure reopens as that failure, not as an empty folder.
                model.listingError = remembered?.errorMessage
            }
            model.notes = ""
            gatherListing(for: tab)
        case .recents:
            // Top Drawer's own history shows immediately; a `system`/`both` source folds
            // in the Spotlight recents asynchronously via `updateLiveItems`.
            model.items = RecentsLister.contents(of: tab).applyingIconStyles(from: tab.iconStyles)
            model.notes = ""
            model.folderURL = nil
        case .fresh:
            // The controller owns both Fresh sources so a late scan cannot replace
            // merged Spotlight results. Refreshes retain the last completed listing.
            if !preserveLiveNotes {
                model.items = []
                model.sparklingItemIDs = []
            }
            model.isLoadingListing = preferences.freshDirectScan && model.items.isEmpty
            model.notes = ""
            model.folderURL = nil
        case .notes:
            model.items = []
            if !preserveLiveNotes {
                model.notes = tab.notes
            }
            model.folderURL = nil
        case .clipboard:
            model.items = []
            model.notes = ""
            model.folderURL = nil
            model.layout = .list
        }
        // Every kind passes through here, so the notes editor learns that the open
        // tab changed — and, for a refresh of the same tab, that it did not. Only a
        // real change is written: `@Published` fires on every assignment, and a
        // refresh happens for unrelated reasons (a screen change, a running-app
        // update), so re-writing the same id would invalidate the drawer for nothing.
        if model.documentID != tab.id { model.documentID = tab.id }
    }

    /// The drawer's flush-to-edge open frame, sized deterministically from the
    /// item count + appearance (not SwiftUI `fittingSize`, which is unreliable for
    /// a ScrollView/LazyVGrid). `DrawerView` fills it.
    private func computeOpenFrame(in visibleFrame: CGRect) -> CGRect {
        let size: CGSize
        if model.kind == .notes {
            size = DrawerMetrics.notesSize(preferredSize: notesDrawerSize, columns: model.columns, rows: model.rows,
                                            iconSize: CGFloat(preferences.iconSize), in: visibleFrame)
        } else {
            size = DrawerMetrics.contentSize(
                itemCount: model.items.count,
                maxSlot: model.items.map(\.slot).max() ?? -1,
                configuredRows: model.rows,
                layout: model.layout,
                iconSize: CGFloat(preferences.iconSize),
                columns: model.columns,
                searchable: model.isSearchable,
                itemFontSize: model.appearance.itemFontSize,
                in: visibleFrame
            )
        }
        // Keep the drawer long enough along the edge that the tab joins its *flat*
        // inner face rather than a rounded corner. The straight run of that face is
        // (extent − 2·radius); make it at least the tab's length so the tab — when
        // centered on the drawer along the edge — meets it flush, with no rounded
        // notch at the join (see the "tab doesn't attach to the drawer" report).
        var content = size
        let radius = model.appearance.cornerRadius(following: preferences.cornerRadius)
        let tabLength = currentEdge.isVertical ? currentTabFrame.height : currentTabFrame.width
        let minExtent = tabLength + 2 * radius
        if currentEdge.isVertical {
            content.height = max(content.height, minExtent)
        } else {
            content.width = max(content.width, minExtent)
        }
        if model.kind == .notes {
            let maximum = NotesDrawerResize.maximumSize(edge: currentEdge, tabFrame: currentTabFrame, in: visibleFrame)
            content.width = min(content.width, maximum.width)
            content.height = min(content.height, maximum.height)
        }
        let frame = EdgeLayout.openDrawerFrame(edge: currentEdge, tabFrame: currentTabFrame, contentSize: content,
                                                tabPosition: model.kind == .notes ? notesDrawerSize?.tabPosition ?? 0.5 : 0.5,
                                                in: visibleFrame)
        updateSquareCorners(for: frame)
        return frame
    }

    private func updateSquareCorners(for frame: CGRect) {
        // When the drawer is clamped toward a screen edge the tab is no longer
        // centered on it and ends up beside an inner corner; square that corner so
        // the tab still joins flush (the minExtent run only covers the centered case).
        let corners = EdgeLayout.drawerInnerCornersToSquare(edge: currentEdge, tabFrame: currentTabFrame,
                                                            drawerFrame: frame,
                                                            radius: model.appearance.cornerRadius(following: preferences.cornerRadius))
        if model.squareInnerStart != corners.start { model.squareInnerStart = corners.start }
        if model.squareInnerEnd != corners.end { model.squareInnerEnd = corners.end }
    }

    // MARK: Notes resizing

    private func handleResize(_ event: NotesDrawerResizeView.Event) {
        switch event {
        case let .began(handle, mouse):
            guard isVisible, !isOpening, model.kind == .notes, let documentID = model.documentID,
                  let screen = currentScreen else { return }
            // Use the settled frame as the drag's origin.
            panel.setFrame(openFrame, display: true)
            panel.alphaValue = 1
            resizeSession = ResizeSession(documentID: documentID, handle: handle, initialMouse: mouse,
                                            initialFrame: openFrame, originalSize: notesDrawerSize,
                                            visibleFrame: screen.visibleFrame)
            model.onMouseEntered?()
        case let .dragged(mouse):
            updateResize(to: mouse)
        case let .ended(mouse):
            updateResize(to: mouse)
            finishResize()
        }
    }

    private func updateResize(to mouse: CGPoint) {
        guard let session = resizeSession else { return }
        var minimum = DrawerMetrics.notesMinimumSize
        let tabExtent = (currentEdge.isVertical ? currentTabFrame.height : currentTabFrame.width)
            + 2 * model.appearance.cornerRadius(following: preferences.cornerRadius)
        if currentEdge.isVertical { minimum.height = max(minimum.height, tabExtent) }
        else { minimum.width = max(minimum.width, tabExtent) }

        let frame = NotesDrawerResize.frame(handle: session.handle, initialFrame: session.initialFrame,
                                             translation: CGSize(width: mouse.x - session.initialMouse.x,
                                                                 height: mouse.y - session.initialMouse.y),
                                             minimumSize: minimum, tabFrame: currentTabFrame, edge: currentEdge,
                                             in: session.visibleFrame)
        guard frame != openFrame,
              let size = NotesDrawerSize(width: Double(frame.width), height: Double(frame.height),
                                           tabPosition: NotesDrawerResize.tabPosition(edge: currentEdge,
                                                                                       tabFrame: currentTabFrame,
                                                                                       drawerFrame: frame)) else { return }
        notesDrawerSize = size
        openFrame = frame
        updateSquareCorners(for: frame)
        panel.setFrame(frame, display: true)
        onFrameChanged?(frame)
    }

    /// Also called before termination saves, so an unfinished drag is persisted.
    func finishResize() {
        guard let session = resizeSession else { return }
        resizeSession = nil
        if openFrame != session.initialFrame, let notesDrawerSize {
            onNotesSizeChanged?(notesDrawerSize, session.documentID)
        } else {
            notesDrawerSize = session.originalSize
        }
        onResizeEnded?()
    }
}
