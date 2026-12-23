import XCTest
@testable import MosemoAPI

final class FocusSessionStateStoreTests: XCTestCase {
    func testSavedSessionSurvivesReopeningAndIsDeleted() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("focus-sessions.sqlite")
        let date = Date(timeIntervalSinceReferenceDate: 800_000_000.123456)
        let session = StoredFocusSession(
            accountID: UUID(), deviceID: UUID(), sessionID: UUID(), startedAt: date, targetSeconds: 60, phase: .review,
            workSeconds: 12.5, pauses: [.init(startedAt: date, endedAt: date.addingTimeInterval(1))],
            pausedAt: nil, endedAt: date.addingTimeInterval(20), lastRunningAt: date, lastObservedAt: date,
            completion: .init(endedAt: date.addingTimeInterval(20), workSeconds: 12, pauses: [], labelID: UUID(), description: "설명"))

        try MosemoAPIStorage.focusSessionStateStore(databaseURL: url).save(session)
        let store = try MosemoAPIStorage.focusSessionStateStore(databaseURL: url)

        XCTAssertEqual(try store.load(accountID: session.accountID, deviceID: session.deviceID), session)
        XCTAssertNil(try store.load(accountID: session.accountID, deviceID: UUID()))
        XCTAssertNil(try store.load(accountID: UUID(), deviceID: session.deviceID))
        try store.delete(accountID: session.accountID, deviceID: session.deviceID)
        XCTAssertNil(try store.load(accountID: session.accountID, deviceID: session.deviceID))
        try store.save(session)
        try store.deleteAll(accountID: session.accountID)
        XCTAssertNil(try store.load(accountID: session.accountID, deviceID: session.deviceID))
    }

    func testUnreadableDatabaseThrows() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(repeating: 0x41, count: 4096).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try MosemoAPIStorage.focusSessionStateStore(databaseURL: url))
    }
}
