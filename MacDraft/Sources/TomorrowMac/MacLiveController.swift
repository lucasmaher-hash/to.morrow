import AppKit
import SwiftUI
import SwiftData
import Shove95Kit
import Combine
import CoreData

/// macOS can answer a longer title by moving the whole item to a tighter spot,
/// where it measures short, moves back and measures long again. Shrinking is
/// always honoured; a growth that gets taken back is not retried for a while.
struct TitleRoom {
    private(set) var value: CGFloat?
    /// Set while a longer title is waiting for its hold to run out.
    private(set) var retryAt: TimeInterval?
    private var grownAt: TimeInterval?
    private var holdUntil: TimeInterval = 0
    private var hold: TimeInterval = 0

    mutating func offer(_ next: CGFloat?, at now: TimeInterval) {
        retryAt = nil
        let old = value ?? 0, new = next ?? 0
        if new < old {
            if let grownAt, now - grownAt < 3 {
                hold = min(max(hold * 2, 20), 120)
                holdUntil = now + hold
            } else {
                hold = 0
            }
            grownAt = nil; value = next
        } else if new > old {
            if now < holdUntil { retryAt = holdUntil; return }
            grownAt = now; value = next
        }
    }
}

/// One Live note shared by every Mac window and its persistent menu-bar control.
/// Uses the iOS model flags, but never starts an iPhone ActivityKit activity.
@MainActor
final class MacLiveController: NSObject, ObservableObject, NSPopoverDelegate {
    @Published private(set) var note: TaskItem?
    @Published private(set) var completing = false
    @Published private(set) var stroke: CGFloat = 0
    @Published private(set) var completionOpacity: Double = 1
    @Published var error: String?
    @Published private(set) var removed: TaskItem?
    @Published private(set) var menuWorkspaceID: String?
    func selectWorkspace(_ id: String) {
        menuWorkspaceID = id == Workspace.defaultID ? nil : id
    }

    private let context: ModelContext
    private let settings: MacSettings
    private var preferenceObserver: AnyCancellable?
    private var storeObserver: AnyCancellable?
    private var item: NSStatusItem!
    private var renderedFace: String?
    private let popover = NSPopover()
    private var completion: Task<Void, Never>?
    private var localDismissMonitor: Any?
    private var globalDismissMonitor: Any?
    private var activationObserver: AnyCancellable?
    private var anchorObserver: AnyCancellable?
    private var roomObserver: AnyCancellable?
    private var titleRoom = TitleRoom()
    private var roomRetry: Task<Void, Never>?
    private var resizeObserver: AnyCancellable?
    private var placed = true
    private var closing = false
    private var reopen = false
    private var dismissedOutside: TimeInterval = 0

    init(context: ModelContext, presentUI: Bool = true, settings: MacSettings? = nil) {
        self.context = context
        self.settings = settings ?? MacSettings()
        super.init()
        reloadFromStore()
        // The last board window can be closed while Live stays in the menu bar.
        // Observe saves and completed imports independently of the board's @Query.
        let center = NotificationCenter.default
        storeObserver = center.publisher(for: ModelContext.didSave, object: context)
            .merge(with: center.publisher(for: .NSPersistentStoreRemoteChange),
                   center.publisher(for: NSPersistentCloudKitContainer.eventChangedNotification))
            .receive(on: RunLoop.main)
            .filter { notification in
                guard notification.name == NSPersistentCloudKitContainer.eventChangedNotification else { return true }
                let event = notification.userInfo?[NSPersistentCloudKitContainer.eventNotificationUserInfoKey]
                    as? NSPersistentCloudKitContainer.Event
                return event?.type == .import && event?.succeeded == true
            }
            .sink { [weak self] _ in self?.reloadFromStore() }
        guard presentUI else { return }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(toggle)
        // Own dismissal so a status-button click cannot auto-close on mouse
        // down and reopen again when the button action arrives.
        item.button?.sendAction(on: .leftMouseDown)
        popover.behavior = .applicationDefined
        popover.animates = true
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: SkeuHost(settings: self.settings) { MacLivePanel(live: self) })
        preferenceObserver = self.settings.$menuTitle.combineLatest(self.settings.$face).receive(on: RunLoop.main).sink { [weak self] _ in
            Task { @MainActor in self?.refreshLabel() }
        }
        // Neighbours, displays and the first placement all change the free room.
        // AppKit resizes the item at its old origin and moves it later, so the
        // right edge is only real again once that move has arrived.
        resizeObserver = center.publisher(for: NSWindow.didResizeNotification, object: item.button?.window)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.placed = false } }
        roomObserver = center.publisher(for: NSWindow.didMoveNotification, object: item.button?.window)
            .handleEvents(receiveOutput: { [weak self] _ in MainActor.assumeIsolated { self?.placed = true } })
            .merge(with: center.publisher(for: NSApplication.didChangeScreenParametersNotification)
                .handleEvents(receiveOutput: { [weak self] _ in MainActor.assumeIsolated { self?.titleRoom = TitleRoom() } }))
            .debounce(for: .milliseconds(150), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.measureRoom() }
        measureRoom()
    }

    /// Remote changes can replace/complete Live while this process stays open.
    func reloadFromStore() {
        guard !completing else { return }
        do {
            let current = try currentNote()
            if note !== current { note = current }
            refreshLabel()
        } catch { self.error = error.localizedDescription }
    }

    private func currentNote() throws -> TaskItem? {
        var request = FetchDescriptor<TaskItem>(
            predicate: #Predicate { $0.isLiveNote && !$0.isCompleted },
            sortBy: [SortDescriptor(\TaskItem.createdAt, order: .reverse)])
        request.fetchLimit = 1
        return try context.fetch(request).first
    }

    @objc private func toggle() {
        // On another display the same click can still arrive twice, see below.
        if closing, ProcessInfo.processInfo.systemUptime - dismissedOutside < 0.2 { return }
        if popover.isShown && !closing { popover.performClose(nil) } else { show() }
    }

    func show() {
        reloadFromStore()
        guard let button = item?.button else { return }
        // A popover still counts as shown for over half a second while it
        // fades. Keep a click made in that time instead of dropping it.
        if closing { reopen = true; return }
        guard !popover.isShown else { return }
        NSApp.activate()
        guard let statusWindow = button.window else { return }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        guard popover.isShown, let window = popover.contentViewController?.view.window else { return }
        window.makeKey()
        // Opening the menu is a read. Only a deliberate click starts editing.
        window.makeFirstResponder(nil)
        button.highlight(true)
        // AppKit resizes the item at its OLD origin, then moves it left or
        // right. Anchor after the move so the arrow still meets the icon.
        anchorObserver = NotificationCenter.default.publisher(for: NSWindow.didMoveNotification, object: statusWindow)
            .receive(on: RunLoop.main)
            .sink { [weak self, weak button] _ in
                guard let self, self.popover.isShown, let button else { return }
                self.popover.positioningRect = button.bounds
            }
        installDismissal()
    }

    func popoverDidClose(_ notification: Notification) {
        closing = false
        guard reopen else { return }
        reopen = false
        show()
    }

    func popoverWillClose(_ notification: Notification) {
        closing = true
        anchorObserver = nil
        popover.contentViewController?.view.window?.makeFirstResponder(nil)
        NotificationCenter.default.post(name: .livePopoverWillClose, object: self)
        item?.button?.highlight(false)
        if let localDismissMonitor { NSEvent.removeMonitor(localDismissMonitor) }
        if let globalDismissMonitor { NSEvent.removeMonitor(globalDismissMonitor) }
        localDismissMonitor = nil; globalDismissMonitor = nil; activationObserver = nil
    }

    private func installDismissal() {
        guard localDismissMonitor == nil else { return }
        localDismissMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self, self.popover.isShown else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 { self.popover.performClose(nil); return nil }
                return event
            }
            // Status clicks are handled once by the button's mouse-down action.
            if event.window === self.item?.button?.window { return event }
            if event.window !== self.popover.contentViewController?.view.window { self.popover.performClose(nil) }
            return event
        }
        // macOS 27 hosts the menu bar in another process, so a click on our own
        // item arrives here first and as the button action about 40 ms later.
        globalDismissMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.popover.isShown, !self.closing else { return }
                if self.item?.button?.window?.frame.contains(NSEvent.mouseLocation) == true { return }
                self.dismissedOutside = ProcessInfo.processInfo.systemUptime
                self.popover.performClose(nil)
            }
        }
        activationObserver = NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.popover.performClose(nil) } }
    }

    func activate(_ task: TaskItem, revealPopover: Bool = false) {
        guard !completing, !task.isCompleted, !task.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        do {
            let arriving = task.bucket(now: .now, calendar: .current) != .today
            let all = try context.fetch(FetchDescriptor<TaskItem>())
            if arriving {
                task.sortOrder = (all.filter { $0.id != task.id && $0.workspaceID == task.workspaceID && $0.bucket(now: .now, calendar: .current) == .today }.map(\.sortOrder).max() ?? 0) + 100
            }
            // Replacing Live only removes focus; the previous task stays in Today.
            for held in try context.fetch(FetchDescriptor<TaskItem>()) where held.id != task.id && (held.isPinned || held.isLiveNote) && !held.isCompleted {
                if held.isLiveNote { held.dueDate = DateEngine.targetDate(for: .today, now: .now, calendar: .current) }
                held.isLiveNote = false; held.isPinned = false
            }
            task.dueDate = DateEngine.targetDate(for: .today, now: .now, calendar: .current)
            settings.place(task, in: .today)
            task.isLiveNote = true; task.isPinned = true
            try context.save()
            note = task; stroke = 0; error = nil; refreshLabel(); if revealPopover { show() }
        } catch { self.error = error.localizedDescription }
    }

    func write(_ raw: String, workspaceID: String? = nil) {
        guard !completing else { return }
        let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        if let note {
            note.title = title
            persist()
        } else {
            let task = TaskItem(); task.title = title; task.workspaceID = workspaceID
            context.insert(task); activate(task)
        }
    }

    /// Matches the iPhone commit boundary: Return, Go or leaving the field.
    /// An empty draft ends the current note; a stale editor cannot replace a
    /// newer note received from another presentation or device.
    @discardableResult
    func commitDraft(_ raw: String, editingNoteID: UUID?, workspaceID: String? = nil) -> Bool {
        guard !completing else { return false }
        // nil means the editor started empty. It is not a wildcard.
        reloadFromStore()
        guard editingNoteID == note?.id else { return false }
        let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty {
            guard let task = note else { return true }
            context.delete(task)
            do { try context.save(); note = nil; error = nil; refreshLabel(); return true }
            catch { context.rollback(); self.error = error.localizedDescription; return false }
        }
        if title != note?.title { write(title, workspaceID: workspaceID) }
        return error == nil
    }

    @discardableResult
    func completeDraft(_ raw: String, editingNoteID: UUID?, workspaceID: String? = nil) -> Task<Void, Never>? {
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              commitDraft(raw, editingNoteID: editingNoteID, workspaceID: workspaceID) else { return nil }
        return complete()
    }

    func setVisible(_ visible: Bool) {
        guard !completing, let note else { return }
        note.isPinned = visible; persist()
    }

    func clear() {
        guard !completing, let task = note else { return }
        task.isPinned = false; task.isLiveNote = false; task.isCompleted = true; task.completedAt = .now
        // A removed Live note stays recoverable in Completed, rather than
        // destroying an existing task or its photo attachments.
        do {
            try context.save(); removed = task; note = nil; refreshLabel()
        } catch { context.rollback(); self.error = error.localizedDescription }
    }

    func undoClear() {
        guard let task = removed, note == nil else { return }
        task.isCompleted = false; task.completedAt = nil
        activate(task); removed = nil
    }

    private func persist() {
        do { try context.save(); error = nil; objectWillChange.send(); refreshLabel() }
        catch { self.error = error.localizedDescription }
    }

    /// macOS drops the WHOLE item, icon included, into the « overflow when it
    /// would reach the camera housing. Neither isVisible nor occlusionState
    /// reports that, so shorten the title before it can happen. The item grows
    /// leftwards from a fixed right edge. nil leaves room for the icon only.
    static func titleLimit(itemMaxX: CGFloat, leftEdge: CGFloat?) -> CGFloat? {
        let widest: CGFloat = 142
        guard let leftEdge else { return widest }
        // Measured on macOS 27: 48 pt stay clear for «; icon and insets take 50.
        let room = itemMaxX - leftEdge - 48 - 50
        return room < 36 ? nil : min(widest, room)
    }

    /// Keep a predictable footprint on crowded menu bars. Measure glyphs
    /// instead of cutting through a word at a fixed character count.
    static func compactTitle(_ raw: String, font: NSFont, limit: CGFloat = 142) -> String {
        let title = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        func width(_ value: String) -> CGFloat { (value as NSString).size(withAttributes: [.font: font]).width }
        guard width(title) > limit else { return title }
        var result = ""
        for character in title {
            if width(result + String(character) + "…") > limit { break }
            result.append(character)
        }
        if let space = result.lastIndex(of: " "), width(String(result[..<space])) > limit * 0.65 {
            result = String(result[..<space])
        }
        return result.trimmingCharacters(in: .whitespaces) + "…"
    }

    private func measureRoom() {
        if placed, let window = item?.button?.window, let screen = window.screen {
            let limit = Self.titleLimit(itemMaxX: window.frame.maxX, leftEdge: screen.auxiliaryTopRightArea?.minX)
            let now = ProcessInfo.processInfo.systemUptime
            titleRoom.offer(limit, at: now)
            roomRetry?.cancel()
            if let retryAt = titleRoom.retryAt {
                // Nothing may move again after the call ends, so ask once more.
                roomRetry = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(retryAt - now))
                    if !Task.isCancelled { self?.measureRoom() }
                }
            }
        }
        refreshLabel()
    }

    private func refreshLabel() {
        guard let button = item?.button else { return }
        if renderedFace != settings.face {
            let glyph = MacLiveGlyph(tint: .black).environmentObject(settings)
                .frame(width: MacLiveGlyph.diameter, height: MacLiveGlyph.diameter)
            let renderer = ImageRenderer(content: glyph)
            renderer.scale = 2
            if let image = renderer.cgImage {
                let icon = NSImage(cgImage: image, size: NSSize(width: MacLiveGlyph.diameter, height: MacLiveGlyph.diameter))
                icon.isTemplate = true
                button.image = icon
                renderedFace = settings.face
            }
        }
        let pinned = note?.isPinned == true ? note?.title : nil
        var label = ""
        if settings.menuTitle, let pinned, let titleLimit = titleRoom.value {
            label = Self.compactTitle(pinned, font: button.font ?? .menuBarFont(ofSize: 0), limit: titleLimit)
        }
        let title = label.isEmpty ? "" : "  " + label
        let position: NSControl.ImagePosition = label.isEmpty ? .imageOnly : .imageLeading
        if button.title != title { button.title = title }
        if button.imagePosition != position { button.imagePosition = position }
        button.toolTip = pinned ?? "to.morrow — open Live"
        button.setAccessibilityLabel(pinned.map { "to.morrow Live: \($0)" } ?? "to.morrow Live")
    }

    /// The native command can run while a SwiftUI field editor still owns
    /// unsaved text. Finish that edit synchronously before starting the strike.
    final class CompletionRequest {
        var allowed = true
    }
    let prepareMenuCompletion = PassthroughSubject<CompletionRequest, Never>()

    @discardableResult
    func completeFromMenu() -> Task<Void, Never>? {
        guard let target = note, !completing else { return nil }
        let request = CompletionRequest()
        prepareMenuCompletion.send(request)
        guard request.allowed, note === target else { return nil }
        return complete()
    }

    @discardableResult
    func complete() -> Task<Void, Never>? {
        guard let task = note, !completing else { return nil }
        reloadFromStore()
        guard note === task else { return nil }
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        completing = true; stroke = 0; completionOpacity = 1; error = nil
        completion = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.completing = false
                self.stroke = 0
                self.completionOpacity = 1
                self.reloadFromStore()
            }
            do {
                try await Task.sleep(for: .milliseconds(reduce ? 0 : 70))
                withAnimation(reduce ? nil : .linear(duration: 0.65)) { self.stroke = 1 }
                try await Task.sleep(for: .milliseconds(reduce ? 0 : 650))
                // Keep the fully crossed-out task readable for a full second.
                try await Task.sleep(for: .seconds(1))
                withAnimation(reduce ? nil : .easeOut(duration: 0.30)) { self.completionOpacity = 0 }
                try await Task.sleep(for: .milliseconds(reduce ? 0 : 300))
                // Today, another window or a sync can change focus during the strike.
                guard try self.currentNote() === task else { return }
                task.isCompleted = true; task.completedAt = .now; task.isPinned = false
                task.isLiveNote = false; task.overduePlaced = false
                task.dueDate = DateEngine.targetDate(for: .today, now: .now, calendar: .current)
                do { try self.context.save() }
                catch { self.context.rollback(); throw error }
                self.popover.performClose(nil)
            } catch is CancellationError {
                return
            } catch { self.error = error.localizedDescription }
        }
        return completion
    }

}

struct MacLivePanel: View {
    @ObservedObject var live: MacLiveController
    @Environment(\.skeu) private var skeu
    var body: some View {
        LiveWell(live: live, workspaceID: live.menuWorkspaceID)
            .padding(22).frame(width: 360)
            .background(skeu.canvas).foregroundStyle(skeu.ink)
    }
}

/// The mobile Live field's geometry and EXACT trough parameters are retained.
/// Board and menu-bar presentations share editing and completion controls.
struct LiveWell: View {
    @ObservedObject var live: MacLiveController
    @Environment(\.skeu) private var skeu
    @Environment(\.skeuTextScale) private var textScale
    var workspaceID: String? = nil
    var transfer: MacTaskTransferCoordinator? = nil
    // A viewing panel follows the model directly, even if AppKit gives the
    // field focus. Only a user write creates a draft with a specific owner.
    private struct Edit {
        let id: UUID?
        let original: String?
        let workspaceID: String?
        var text: String
    }
    @State private var edit: Edit?
    private var draft: String { edit?.text ?? live.note?.title ?? "" }
    private var editor: Binding<String> {
        Binding(get: { draft }, set: { text in
            // AppKit echoes the original value when a field resigns focus.
            guard text != draft else { return }
            if edit == nil { edit = Edit(id: live.note?.id, original: live.note?.title, workspaceID: workspaceID, text: text) }
            else { edit?.text = text }
        })
    }
    @FocusState private var focused: Bool
    @State private var ownerWindow: NSWindow?
    var body: some View {
        VStack(spacing: 20) {
            Group {
                if live.completing {
                    Text(live.note?.title ?? draft).font(SkeuFont.at(22 * textScale, weight: .medium))
                        .textRenderer(LiveStrikeRenderer(progress: live.stroke))
                } else {
                    // Keep the editor mounted even before it receives focus.
                    // Gating its existence on its own FocusState loses the
                    // first click before AppKit can create a field editor.
                    TextField("", text: editor, axis: .vertical)
                        .accessibilityLabel("Live task")
                        .accessibilityHint("What are you doing?")
                        .multilineTextAlignment(.center)
                        .textFieldStyle(.plain).font(SkeuFont.at(22 * textScale, weight: .medium))
                        .frame(maxWidth: .infinity)
                        .overlay {
                            // AppKit's native placeholder ignores multiline
                            // alignment. Draw it in the same centred field slot.
                            if draft.isEmpty {
                                Text("What are you doing?")
                                    .font(SkeuFont.at(22 * textScale, weight: .medium))
                                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                                    .foregroundStyle(skeu.inkFaint)
                                    .multilineTextAlignment(.center)
                                    .frame(maxWidth: .infinity, alignment: .center)
                                    .allowsHitTesting(false).accessibilityHidden(true)
                            }
                        }
                        .focused($focused).onSubmit { commit(); focused = false }
                        .onKeyPress(.return) { commit(); focused = false; return .handled }

                }
            }
            .opacity(transfer?.isLiveTransfer == true ? 0 : live.completionOpacity)
            .multilineTextAlignment(.center).foregroundStyle(skeu.ink)
            .frame(maxWidth: .infinity).padding(20).frame(height: 260)
            .skeuTrough(RoundedRectangle(cornerRadius: SkeuRadius.lg, style: .continuous), height: 64, fillStop: 0.26, shadeScale: 0.65, fillLift: 0.55)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("macBoard")) } action: { transfer?.recordLiveWell($0) }
            .onDisappear { transfer?.recordLiveWell(nil) }
            .contentShape(RoundedRectangle(cornerRadius: SkeuRadius.lg)).onTapGesture { if !live.completing { focused = true } }
            HStack(spacing: SkeuSpace.md) {
                Button(action: toggleLive) {
                    Group {
                        if live.note == nil && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            HStack(spacing: SkeuSpace.sm) {
                                MacLiveGlyph(tint: skeu.ink)
                                    .frame(width: MacLiveGlyph.diameter, height: MacLiveGlyph.diameter)
                                Text("Go").font(SkeuFont.at(SkeuToggle.label * textScale, weight: .medium))
                            }
                        } else {
                            HStack(spacing: SkeuSpace.sm) {
                                MacLiveGlyph(tint: onAir ? skeu.ink : skeu.inkMuted)
                                    .frame(width: MacLiveGlyph.diameter, height: MacLiveGlyph.diameter)
                                Text(onAir ? "Live" : "Off air")
                                    .font(SkeuFont.at(SkeuToggle.label * textScale, weight: .medium))
                                    .foregroundStyle(onAir ? skeu.ink : skeu.inkMuted)
                            }.skeuPulse(onAir).opacity(onAir ? 1 : 0.55)
                                .animation(SkeuMotion.tint, value: onAir)
                        }
                    }.padding(.horizontal, SkeuSpace.lg)
                        .frame(maxWidth: .infinity).frame(height: SkeuTopBar.control)
                        .skeuGlass(Capsule(), height: SkeuTopBar.control, prominent: true)
                        .contentShape(Capsule())
                }.buttonStyle(MacSkeuTapStyle())
                    .accessibilityLabel(onAir ? "Showing in the menu bar" : "Show task in menu bar")
                Button {
                    if commit() { live.complete() }
                    focused = false
                } label: {
                    SkeuChromeGlyph(kind: .check, face: SkeuFont.face, size: 15.4, tint: skeu.ink)
                        .foregroundStyle(skeu.ink).opacity(hasText ? 1 : 0.55)
                        .animation(SkeuMotion.tint, value: hasText)
                        .frame(width: SkeuTopBar.control, height: SkeuTopBar.control)
                        .skeuGlass(Circle(), height: SkeuTopBar.control)
                        .contentShape(Circle())
                }.buttonStyle(MacSkeuTapStyle())
                    .disabled(!hasText).help("Complete Live task").accessibilityLabel("Complete Live task")
            }.disabled(live.completing)
            if let error = live.error { Text(error).font(.system(size: 12)).foregroundStyle(skeu.critical) }
        }
        .background(LiveWindowReader { ownerWindow = $0 })
        .onChange(of: focused) { _, isFocused in
            if !isFocused { commit() }
        }
        .onReceive(live.prepareMenuCompletion) { request in
            guard edit != nil else { return }
            guard hasText, commit() else { request.allowed = false; return }
            focused = false
        }
        .onReceive(NotificationCenter.default.publisher(for: .livePopoverWillClose, object: live)) { _ in
            guard transfer == nil else { return }
            commit()
            focused = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notification in
            guard let window = notification.object as? NSWindow, window === ownerWindow else { return }
            if focused { commit(); focused = false }
        }
        .onDisappear { commit(); focused = false }
    }
    private var onAir: Bool { live.note?.isPinned == true }
    private var hasText: Bool { !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private func toggleLive() {
        guard !live.completing else { return }
        guard live.note != nil || hasText else { focused = true; return }
        let wasOnAir = onAir
        let existing = live.note != nil
        if commit(), existing { live.setVisible(!wasOnAir) }
        focused = false
    }
    @discardableResult
    private func commit() -> Bool {
        guard let edit else { return true }
        self.edit = nil
        guard edit.id == live.note?.id, edit.original == live.note?.title else {
            live.error = "Live changed elsewhere. The newer task was kept."
            return false
        }
        let title = edit.text.replacingOccurrences(of: "\n", with: " ")
        return live.commitDraft(title, editingNoteID: edit.id, workspaceID: edit.workspaceID)
    }
}

/// Draw against the actual text-line bounds, so a wrapped title is fully
/// readable and each strike starts at the line's left edge, never its centre.
struct LiveStrikeRenderer: TextRenderer, Animatable {
    @Environment(\.skeu) private var skeu
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }
    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            for run in line { context.draw(run) }
            let bounds = line.typographicBounds.rect
            var path = Path()
            path.move(to: CGPoint(x: bounds.minX, y: bounds.midY))
            path.addLine(to: CGPoint(x: bounds.minX + bounds.width * max(0, min(1, progress)), y: bounds.midY))
            context.stroke(path, with: .color(skeu.ink), style: StrokeStyle(lineWidth: progress > 0 ? 1.5 : 0, lineCap: .round))
        }
    }
}


private extension Notification.Name {
    static let livePopoverWillClose = Notification.Name("to.morrow.livePopoverWillClose")
}

/// Scope key-window notifications to this Live editor's own presentation.
private struct LiveWindowReader: NSViewRepresentable {
    let changed: (NSWindow?) -> Void
    func makeNSView(context: Context) -> Probe { let view = Probe(); view.changed = changed; return view }
    func updateNSView(_ view: Probe, context: Context) { view.changed = changed }
    static func dismantleNSView(_ view: Probe, coordinator: ()) { MacEditingRegions.views.remove(view); view.changed?(nil) }
    final class Probe: NSView {
        var changed: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            MacEditingRegions.views.remove(self)
            if window != nil { MacEditingRegions.views.add(self) }
            DispatchQueue.main.async { [weak self] in self?.changed?(self?.window) }
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
