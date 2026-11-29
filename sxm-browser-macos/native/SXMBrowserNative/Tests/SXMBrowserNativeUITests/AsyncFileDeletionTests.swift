import Foundation
import Testing
@testable import SXMBrowserNativeUI

private final class DeletionProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var offMainThreadResults: [Bool] = []
    private var failingURLs: Set<URL> = []
    private var gate: DispatchSemaphore?
    private let trashDirectory: URL?

    init(
        failingURLs: Set<URL> = [],
        blockWithGate: Bool = false,
        trashDirectory: URL? = nil
    ) {
        self.failingURLs = failingURLs
        self.trashDirectory = trashDirectory
        if blockWithGate {
            self.gate = DispatchSemaphore(value: 0)
        }
    }

    func trash(_ url: URL) throws -> URL? {
        lock.lock()
        offMainThreadResults.append(!Thread.isMainThread)
        let semaphore = gate
        let shouldFail = failingURLs.contains(url)
        lock.unlock()

        semaphore?.wait()
        if shouldFail {
            throw NSError(
                domain: "AsyncFileDeletionTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Simulated failure"]
            )
        }
        return trashDirectory?.appendingPathComponent(url.lastPathComponent)
    }

    func releaseGate() {
        lock.lock()
        let semaphore = gate
        lock.unlock()
        semaphore?.signal()
    }

    var allRanOffMainThread: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !offMainThreadResults.isEmpty && offMainThreadResults.allSatisfy { $0 }
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return offMainThreadResults.count
    }
}

@MainActor
@Test
func performDeleteFilesRunsOffMainThreadManagesBusyLockAndReconcilesState() async {
    let model = AppModel()
    let f1 = makeTestSXM(filename: "d1.sxm", modifiedOffset: 10)
    let f2 = makeTestSXM(filename: "d2.sxm", modifiedOffset: 20)
    let f3 = makeTestSXM(filename: "d3.sxm", modifiedOffset: 30)
    model.dataset.files = [f1, f2, f3]
    model.select(f1)

    let simulatedTrashDir = URL(fileURLWithPath: "/tmp/async-deletion-trash", isDirectory: true)
    let probe = DeletionProbe(blockWithGate: true, trashDirectory: simulatedTrashDir)
    model.confirmDeletion = { _ in
        await Task.yield()
        return true
    }
    model.tagAndDeletion.trashFile = { url in try probe.trash(url) }
    var presentedAlerts: [([String], [String])] = []
    model.presentDeletionResultAlert = { trashed, failed in
        presentedAlerts.append((trashed, failed))
    }

    let task = Task { @MainActor in
        await model.performDeleteFiles([f1])
    }

    for _ in 0..<100 where !model.dataset.isDeletingFiles {
        await Task.yield()
    }
    #expect(model.dataset.isDeletingFiles)
    #expect(model.isMetadataBusy)

    probe.releaseGate()
    await task.value

    #expect(!model.dataset.isDeletingFiles)
    #expect(!model.isMetadataBusy)
    #expect(probe.allRanOffMainThread)
    #expect(model.dataset.files.map(\.id) == [f2.id, f3.id])
    #expect(model.selectedID == f2.id)
    #expect(presentedAlerts.isEmpty)
    #expect(model.noticePresentation.toast?.title == "Moved to Trash")
    #expect(model.noticePresentation.toast?.actions == [.undoLastDeletion])
}

@MainActor
@Test
func performDeleteFilesHandlesPartialFailureAndReportsExactResults() async {
    let model = AppModel()
    let f1 = makeTestSXM(filename: "ok1.sxm", modifiedOffset: 10)
    let f2 = makeTestSXM(filename: "fail2.sxm", modifiedOffset: 20)
    let f3 = makeTestSXM(filename: "ok3.sxm", modifiedOffset: 30)
    model.dataset.files = [f1, f2, f3]
    model.select(f1)

    let probe = DeletionProbe(failingURLs: [f2.path])
    model.confirmDeletion = { _ in
        await Task.yield()
        return true
    }
    model.tagAndDeletion.trashFile = { url in try probe.trash(url) }
    var presentedAlerts: [([String], [String])] = []
    model.presentDeletionResultAlert = { trashed, failed in
        presentedAlerts.append((trashed, failed))
    }

    await model.performDeleteFiles([f1, f2, f3])

    #expect(probe.allRanOffMainThread)
    #expect(!model.isMetadataBusy)
    #expect(model.dataset.files.map(\.filename) == ["fail2.sxm"])
    #expect(presentedAlerts.count == 1)
    #expect(presentedAlerts[0].0 == ["ok1.sxm", "ok3.sxm"])
    #expect(presentedAlerts[0].1 == ["fail2.sxm"])
}

@MainActor
@Test
func performDeleteFilesAbortsWhenSessionChangesDuringAsyncConfirmation() async {
    let model = AppModel()
    let initialSessionID = UUID()
    model.dataset.currentSessionID = initialSessionID
    let f1 = makeTestSXM(filename: "d1.sxm", modifiedOffset: 10)
    model.dataset.files = [f1]

    let probe = DeletionProbe()
    model.confirmDeletion = { _ in
        model.dataset.currentSessionID = UUID()
        return true
    }
    model.tagAndDeletion.trashFile = { url in
        try probe.trash(url)
    }

    await model.performDeleteFiles([f1])

    #expect(probe.callCount == 0)
    #expect(model.dataset.files.map(\.id) == [f1.id])
}
