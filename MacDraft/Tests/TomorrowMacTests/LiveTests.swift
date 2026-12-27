import CoreData
import AppKit
import Testing
import SwiftData
import Foundation
import Shove95Kit
@testable import TomorrowMac

@MainActor
struct LiveTests {
    private func store() throws -> ModelContainer {
        let schema = Schema([TaskItem.self, TaskPhoto.self, Workspace.self])
        return try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none))
    }

    @Test func liveAndTodayShareIdentityAndFutureTasksMoveToToday() throws {
        let container = try store(), context = container.mainContext
        let task = TaskItem(); task.title = "Tomorrow"
        task.dueDate = DateEngine.targetDate(for: .tomorrow, now: .now, calendar: .current)
        context.insert(task)
        let live = MacLiveController(context: context, presentUI: false)
        live.activate(task)
        #expect(task.isVisible(in: .today, now: .now, calendar: .current))
        #expect(!task.isVisible(in: .tomorrow, now: .now, calendar: .current))
        #expect(live.note?.id == task.id)
        task.title = "Edited in Today"
        #expect(live.note?.title == "Edited in Today")
        _ = MacTaskActions.toggleCompleted(task)
        #expect(!task.isLiveNote && !task.isPinned)
        live.reloadFromStore()
        #expect(live.note == nil)
        #expect(task.isVisible(in: .today, now: .now, calendar: .current))
        #expect(try context.fetchCount(FetchDescriptor<TaskItem>()) == 1)
    }

    @Test func typingLiveCreatesOneTodayRecordInTheSelectedWorkspace() throws {
        let container = try store(), context = container.mainContext
        let live = MacLiveController(context: context, presentUI: false)
        live.write("Focus at work", workspaceID: Workspace.workID)
        let note = try #require(live.note)
        #expect(note.workspaceID == Workspace.workID)
        #expect(note.isVisible(in: .today, now: .now, calendar: .current))
        live.write("Edited focus")
        #expect(live.note?.id == note.id)
        #expect(try context.fetchCount(FetchDescriptor<TaskItem>()) == 1)
    }

    @Test func replaceAndHidePreserveTasks() throws {
        let container = try store(), context = container.mainContext
        let first = TaskItem(), second = TaskItem()
        first.title = "First"; second.title = "Second"
        context.insert(first); context.insert(second)
        let live = MacLiveController(context: context, presentUI: false)
        live.activate(first); live.activate(second)
        #expect(!first.isLiveNote && !first.isPinned && !first.isCompleted)
        #expect(second.isLiveNote && second.isPinned)
        live.setVisible(false)
        #expect(live.note?.id == second.id && !second.isPinned)
        live.write("Edited")
        #expect(live.note?.id == second.id && second.title == "Edited")
        #expect(try context.fetch(FetchDescriptor<TaskItem>()).count == 2)
        live.clear()
        #expect(live.note == nil && second.isCompleted)
        live.undoClear()
        #expect(live.note?.id == second.id && !second.isCompleted)
    }

    @Test func openingLiveRefreshesACompletedOrReplacedTask() throws {
        let container = try store(), context = container.mainContext
        let first = TaskItem(), second = TaskItem()
        first.title = "Old"; second.title = "Current"
        context.insert(first); context.insert(second)
        let live = MacLiveController(context: context, presentUI: false)
        live.activate(first)
        first.isCompleted = true; first.isLiveNote = false; first.isPinned = false
        second.isLiveNote = true; second.isPinned = true
        try context.save()
        live.show()
        #expect(live.note?.id == second.id)
        second.isCompleted = true; second.isLiveNote = false
        try context.save()
        live.show()
        #expect(live.note == nil)
    }

    @Test func completionWaitsForAnimationAndSurvivesReload() async throws {
        let container = try store(), context = container.mainContext
        let task = TaskItem(); task.title = "Finish this"
        context.insert(task)
        let live = MacLiveController(context: context, presentUI: false)
        live.activate(task)
        let reopened = MacLiveController(context: context, presentUI: false)
        #expect(reopened.note?.id == task.id)
        let completion = try #require(live.complete())
        #expect(live.complete() == nil) // second click cannot schedule another finish
        #expect(live.completing && !task.isCompleted)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!task.isCompleted && live.note?.id == task.id)
        try await Task.sleep(for: .milliseconds(750))
        #expect(!task.isCompleted && live.completing && live.stroke == 1)
        await completion.value
        #expect(task.isCompleted && !task.isLiveNote && !task.isPinned)
        #expect(live.note == nil && !live.completing)
        #expect(task.completedAt != nil && task.bucket(now: .now, calendar: .current) == .today)
        #expect(MacLiveController(context: context, presentUI: false).note == nil)
    }
    @Test func committingAnEmptyLiveDraftEndsTheNoteLikeOnPhone() throws {
        let container = try store(), context = container.mainContext
        let live = MacLiveController(context: context, presentUI: false)
        live.write("Erase me")
        let id = try #require(live.note?.id)
        #expect(live.commitDraft("  ", editingNoteID: id))
        #expect(live.note == nil)
        #expect(try context.fetchCount(FetchDescriptor<TaskItem>()) == 0)
    }

    @Test func editingOffAirPreservesItsIdentityAndDoesNotRepin() throws {
        let container = try store(), context = container.mainContext
        let live = MacLiveController(context: context, presentUI: false)
        live.write("Focus")
        let id = try #require(live.note?.id)
        live.setVisible(false)
        #expect(live.commitDraft("Edited off air", editingNoteID: id))
        #expect(live.note?.id == id && live.note?.isPinned == false)
        #expect(live.note?.title == "Edited off air")
        let replacement = TaskItem(); replacement.title = "Replacement"; context.insert(replacement)
        live.activate(replacement)
        #expect(!live.commitDraft("stale edit", editingNoteID: id))
        #expect(live.note?.title == "Replacement")
    }

    @Test func checkCompletesAnUncommittedDraftWithoutNeedingGoFirst() async throws {
        let container = try store(), context = container.mainContext
        let live = MacLiveController(context: context, presentUI: false)
        let completion = try #require(live.completeDraft("Finish draft", editingNoteID: nil, workspaceID: Workspace.workID))
        let task = try #require(live.note)
        #expect(live.completing && !task.isCompleted)
        #expect(live.completeDraft("Finish draft", editingNoteID: nil) == nil)
        await completion.value
        #expect(task.isCompleted && !task.isLiveNote && !task.isPinned)
        #expect(task.workspaceID == Workspace.workID)
        #expect(task.isVisible(in: .today, now: .now, calendar: .current))
        #expect(try context.fetchCount(FetchDescriptor<TaskItem>()) == 1)
    }

    @Test func untouchedEmptyEditorCannotDeleteOrRenameAnArrivingTask() throws {
        let container = try store(), context = container.mainContext
        let live = MacLiveController(context: context, presentUI: false)
        live.write("Incoming")
        let task = try #require(live.note)
        #expect(!live.commitDraft("Old draft", editingNoteID: nil))
        #expect(task.title == "Incoming")
        #expect(!live.commitDraft("", editingNoteID: nil))
        #expect(live.note?.id == task.id)
        #expect(try context.fetchCount(FetchDescriptor<TaskItem>()) == 1)
    }

    @Test func taskMovedDuringCompletionStaysInTomorrow() async throws {
        let container = try store(), context = container.mainContext
        let settings = MacSettings(defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        let live = MacLiveController(context: context, presentUI: false, settings: settings)
        live.write("Send file")
        let task = try #require(live.note)
        let completion = try #require(live.complete())
        MacTaskActions.placeOnBoard(task, in: .tomorrow, before: nil, tasks: [task], settings: settings)
        try context.save()
        live.reloadFromStore()
        await completion.value
        #expect(!task.isCompleted && task.completedAt == nil)
        #expect(settings.bucket(for: task) == .tomorrow)
        #expect(!live.completing && live.note == nil)
    }

    @Test func popupCannotFinishAnAlreadyReplacedTask() async throws {
        let container = try store(), context = container.mainContext
        let live = MacLiveController(context: context, presentUI: false)
        live.write("First")
        let first = try #require(live.note)
        let completion = try #require(live.complete())
        first.isLiveNote = false
        first.isPinned = false
        let other = TaskItem()
        other.title = "Replacement"
        other.isLiveNote = true
        other.isPinned = true
        context.insert(other)
        try context.save()
        await completion.value
        #expect(!first.isCompleted)
        #expect(live.note?.id == other.id && !live.completing)
    }
    @Test func savedChangesReachLiveWithoutAnyBoardWindow() async throws {
        let container = try store(), context = container.mainContext
        let live = MacLiveController(context: context, presentUI: false)
        let task = TaskItem()
        task.title = "Arrived while closed"
        task.isLiveNote = true
        task.isPinned = true
        context.insert(task)
        try context.save()
        for _ in 0..<20 where live.note == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(live.note?.id == task.id)
        _ = MacTaskActions.toggleCompleted(task)
        try context.save()
        for _ in 0..<20 where live.note != nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(live.note == nil)
    }
    @Test func statusTextIsSingleLineAndFitsTheMenuBar() {
        let font = NSFont.menuBarFont(ofSize: 0)
        #expect(MacLiveController.compactTitle("  Send\n  the file ", font: font) == "Send the file")
        for raw in [String(repeating: "W", count: 32), String(repeating: "👩🏽‍💻", count: 24), "Send the final proposal to the team before Friday"] {
            let text = MacLiveController.compactTitle(raw, font: font)
            #expect(text.hasSuffix("…"))
            #expect((text as NSString).size(withAttributes: [.font: font]).width <= 142)
        }
    }
    @Test func titleShrinksBeforeTheMenuBarHidesTheIcon() throws {
        // Measured beside a notch at 718: an item reaching left of 766 vanished.
        let font = NSFont.menuBarFont(ofSize: 0)
        for maxX in stride(from: CGFloat(860), through: 1100, by: 20) {
            let limit = try #require(MacLiveController.titleLimit(itemMaxX: maxX, leftEdge: 718))
            let label = MacLiveController.compactTitle("Send the final proposal to Munich", font: font, limit: limit)
            let width = (label as NSString).size(withAttributes: [.font: font]).width
            #expect(maxX - width - 50 >= 766)
        }
        #expect(MacLiveController.titleLimit(itemMaxX: 840, leftEdge: 718) == nil)
        #expect(MacLiveController.titleLimit(itemMaxX: 1100, leftEdge: 718) == 142)
        #expect(MacLiveController.titleLimit(itemMaxX: 840, leftEdge: nil) == 142)
    }

    /// A crowded bar (call, dictation) moves the item by its own width: titled
    /// it sits where there is no room, icon only it sits where there is plenty.
    @Test func titleStopsBouncingWhenTheBarMovesTheItem() {
        var room = TitleRoom(), changes = 0, now: TimeInterval = 100
        for _ in 0..<70 { // one minute, a move about every 0.85 s
            let before = room.value
            room.offer(before == nil ? 142 : nil, at: now)
            if room.value != before { changes += 1 }
            now += 0.85
        }
        #expect(changes <= 6)
        #expect(room.value == nil)
    }

    @Test func titleReturnsOnceTheBarHasRoomAgain() {
        var room = TitleRoom()
        room.offer(142, at: 0)
        room.offer(60, at: 10) // a real neighbour: shrink at once, no hold
        #expect(room.value == 60)
        room.offer(142, at: 11)
        #expect(room.value == 142)
        room.offer(nil, at: 12) // that growth was taken back
        room.offer(142, at: 20)
        #expect(room.value == nil && room.retryAt == 32)
        room.offer(142, at: 32)
        #expect(room.value == 142 && room.retryAt == nil)
    }

    @Test func backgroundImportDeliveryIsSafeWithAnOpenLiveController() async throws {
        let container = try store()
        let live = MacLiveController(context: container.mainContext, presentUI: false)
        await Task.detached {
            NotificationCenter.default.post(name: NSPersistentCloudKitContainer.eventChangedNotification, object: nil)
            NotificationCenter.default.post(name: .NSPersistentStoreRemoteChange, object: nil)
        }.value
        try await Task.sleep(for: .milliseconds(50))
        #expect(live.note == nil && live.error == nil)
    }
}

extension LiveTests {
    @Test func newMenuDraftUsesTheSelectedBoardWithoutMovingExistingTasks() throws {
        let container = try store()
        let live = MacLiveController(context: container.mainContext, presentUI: false)
        live.selectWorkspace(Workspace.workID)
        #expect(live.commitDraft("Design review", editingNoteID: nil, workspaceID: live.menuWorkspaceID))
        let task = try #require(live.note)
        #expect(task.workspaceID == Workspace.workID)
        live.selectWorkspace(Workspace.defaultID)
        #expect(live.menuWorkspaceID == nil)
        #expect(live.commitDraft("Review concepts", editingNoteID: task.id, workspaceID: live.menuWorkspaceID))
        #expect(task.workspaceID == Workspace.workID)
        #expect(try container.mainContext.fetchCount(FetchDescriptor<TaskItem>()) == 1)
    }
}

extension LiveTests {
    @Test func nativeMenuSavesTheOpenEditorAndRespectsARejectedDraft() async throws {
        let container = try store()
        let live = MacLiveController(context: container.mainContext, presentUI: false)
        live.write("Original")
        let task = try #require(live.note)
        let reject = live.prepareMenuCompletion.sink { $0.allowed = false }
        #expect(live.completeFromMenu() == nil)
        #expect(!task.isCompleted && !live.completing)
        reject.cancel()
        let save = live.prepareMenuCompletion.sink { request in
            request.allowed = live.commitDraft("Final title", editingNoteID: task.id)
        }
        let completion = try #require(live.completeFromMenu())
        save.cancel()
        #expect(task.title == "Final title")
        await completion.value
        #expect(task.isCompleted && live.note == nil)
    }
}
