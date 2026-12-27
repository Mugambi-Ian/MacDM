import Foundation
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing

@testable import MacDMStore

/// The disk is full when the list is written for the last time.
@Test func aFailedFinalSaveIsReportedAndLeavesTheOldFiles() async throws {
    let temp = try TemporaryDirectory()
    let paths = temp.paths
    let old = [makeJob(1), makeJob(2)]
    let writer = FileJobStore(paths: paths)
    for job in old { await writer.upsert(job) }
    try await writer.flush()

    let store = FileJobStore(paths: paths, clock: ManualClock())
    #expect(try await store.loadAll().count == 2)
    let list = try Data(contentsOf: paths.jobsFile)
    let backup = try Data(contentsOf: paths.jobsBackupFile)
    await store.upsert(makeJob(3))
    let files = try FileManager.default.contentsOfDirectory(atPath: paths.dataDirectory.path(percentEncoded: false)).sorted()
    // Some of it still fits.
    var full = AtomicFile.Disk()
    full.write = { descriptor, bytes in
        if lseek(descriptor, 0, SEEK_CUR) == 0 { return Darwin.write(descriptor, bytes.baseAddress, 100) }
        errno = ENOSPC
        return -1
    }
    await AtomicFile.$disk.withValue(full) {
        for _ in 0..<2 { await #expect(throws: POSIXError(.ENOSPC)) { try await store.flush() } }
    }
    #expect(try Data(contentsOf: paths.jobsFile) == list)
    #expect(try Data(contentsOf: paths.jobsBackupFile) == backup)
    #expect(try FileManager.default.contentsOfDirectory(atPath: paths.dataDirectory.path(percentEncoded: false)).sorted() == files)
    // Once there is room, nothing is lost.
    try await store.flush()
    #expect(try await FileJobStore(paths: paths).loadAll().count == 3)
}

/// A power cut must not undo the owner's list or settings. Progress is saved every two seconds, and an
/// older one only costs two seconds more.
@Test func theListAndTheSettingsReachTheDriveItself() async throws {
    let temp = try TemporaryDirectory()
    let paths = temp.paths
    let asked = Mutex<[AtomicFile.Durability]>([])
    var disk = AtomicFile.Disk()
    let real = disk.flush
    disk.flush = { descriptor, durability in
        asked.withLock { $0.append(durability) }
        return real(descriptor, durability)
    }
    func flushes(_ work: () async throws -> Void) async throws -> [AtomicFile.Durability] {
        asked.withLock { $0 = [] }
        try await AtomicFile.$disk.withValue(disk) { try await work() }
        return asked.withLock { $0 }
    }
    let jobs = FileJobStore(paths: paths, clock: ManualClock())
    await jobs.upsert(makeJob(1))
    #expect(try await flushes { try await jobs.flush() } == [.drive, .drive])
    let settings = FileSettingsStore(paths: paths, clock: ManualClock())
    try await settings.update { $0.maxRunningJobs = 7 }
    #expect(try await flushes { try await settings.flush() } == [.drive, .drive])
    let resume = FileResumeStore(paths: paths)
    #expect(try await flushes { try resume.save(ResumeState(jobID: UUID(), partPath: "/x", total: 1, segments: [])) } == [.system, .system])
}
