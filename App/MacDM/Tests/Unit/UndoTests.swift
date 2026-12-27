import Foundation
import MacDMModels
import Testing
@testable import MacDM

@MainActor
struct UndoTests {
    private func started(_ jobs: (Fixture) -> [Job]) async -> (Fixture, UndoManager, [Job]) {
        let fixture = Fixture()
        let undo = UndoManager()
        undo.groupsByEvent = false
        fixture.model.undoManager = undo
        await fixture.model.start()
        let list = jobs(fixture)
        await fixture.queue.insert(list)
        await fixture.eventually { fixture.model.visible.count == list.count }
        return (fixture, undo, list)
    }

    @Test func U6_removingACompletedDownloadCanBeUndoneAndRedone() async {
        let (fixture, undo, jobs) = await started { [$0.job("a.zip", index: 1), $0.job("b.zip", index: 2)] }
        fixture.model.requestRemove([jobs[0].id])
        #expect(fixture.model.removal == nil, "completed downloads leave without a question")
        await fixture.eventually { fixture.names == ["b.zip"] }
        undo.undo()
        await fixture.eventually { fixture.names == ["a.zip", "b.zip"] }
        undo.redo()
        await fixture.eventually { fixture.names == ["b.zip"] }
    }

    @Test func removingAnUnfinishedDownloadAsksFirst() async {
        let (fixture, undo, jobs) = await started {
            [$0.job("a.zip", index: 1), $0.job("b.zip", .paused, index: 2)]
        }
        fixture.model.requestRemove(Set(jobs.map(\.id)))
        let removal = try! #require(fixture.model.removal)
        #expect(removal.affected.map(\.name) == ["b.zip"])
        #expect(fixture.names.count == 2)
        fixture.model.confirmRemove(removal, keepPartFiles: false)
        await fixture.eventually { fixture.names.isEmpty }
        // Only the completed one comes back.
        undo.undo()
        await fixture.eventually { fixture.names == ["a.zip"] }
    }

    @Test func removeAndDeleteKeepsWhatCouldNotBeTrashed() async {
        let (fixture, _, jobs) = await started { [$0.job("a.zip", index: 1), $0.job("b.zip", index: 2)] }
        fixture.system.refusesToRecycle = [URL(filePath: jobs[1].finalPath!)]
        fixture.model.perform(.removeAndDelete, on: Set(jobs.map(\.id)))
        let removal = try! #require(fixture.model.fileRemoval)
        await fixture.model.confirmRemoveAndDelete(removal)
        await fixture.eventually { fixture.names == ["b.zip"] }
        #expect(fixture.system.recycled == [URL(filePath: jobs[0].finalPath!)])
        #expect(fixture.model.alertMessage != nil)
    }

    @Test func priorityAndCategoryChangesUndo() async {
        let (fixture, undo, jobs) = await started { [$0.job("a.zip")] }
        let box = { fixture.model.boxes[jobs[0].id]!.row.job }
        fixture.model.setPriority([jobs[0].id], 1)
        await fixture.eventually { box().priority == 1 }
        undo.undo()
        await fixture.eventually { box().priority == 0 }
        fixture.model.setCategory([jobs[0].id], .music)
        await fixture.eventually { box().category == .music && !box().autoCategory }
        undo.undo()
        await fixture.eventually { box().category == .archives && box().autoCategory }
    }

    @Test func reorderingByDragUndoes() async {
        let (fixture, undo, jobs) = await started { fixture in
            (1...5).map { fixture.job("\($0)", .paused, index: $0) }
        }
        // Rows 2 and 4 dropped above row 1.
        fixture.model.drop([jobs[1].id, jobs[3].id], at: 0)
        await fixture.eventually { fixture.names == ["2", "4", "1", "3", "5"] }
        undo.undo()
        await fixture.eventually { fixture.names == ["1", "2", "3", "4", "5"] }
        undo.redo()
        await fixture.eventually { fixture.names == ["2", "4", "1", "3", "5"] }
    }

    @Test func moveToTopAndBottomAndNoReorderWhileSorted() async {
        let (fixture, _, jobs) = await started { fixture in
            (1...3).map { fixture.job("\($0)", .paused, index: $0) }
        }
        fixture.model.perform(.moveTop, on: [jobs[2].id])
        await fixture.eventually { fixture.names == ["3", "1", "2"] }
        fixture.model.perform(.moveBottom, on: [jobs[2].id])
        await fixture.eventually { fixture.names == ["1", "2", "3"] }
        fixture.model.sort = TableSort(column: .name, ascending: false)
        fixture.model.drop([jobs[0].id], at: 0)
        try? await Task.sleep(for: .milliseconds(100))
        fixture.model.sort = .queueOrder
        #expect(fixture.names == ["1", "2", "3"])
    }
}
