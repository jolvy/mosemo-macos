import XCTest
@testable import MosemoApp

@MainActor
final class AppUpdaterTests: XCTestCase {
    func testNewCommitIsBuiltAndNotRebuiltWhileReady() async {
        var commands: [String] = []
        let updater = AppUpdater(isAvailable: true) { command in
            commands.append(command)
            return command == "check" ? 10 : 0
        }
        await updater.checkForUpdate()
        await updater.checkForUpdate()
        XCTAssertEqual(updater.state, .ready)
        XCTAssertEqual(commands, ["check", "prepare"])
    }

    func testUpToDateDoesNotBuild() async {
        var commands: [String] = []
        let updater = AppUpdater(isAvailable: true) { commands.append($0); return 0 }
        await updater.checkForUpdate()
        XCTAssertEqual(updater.state, .upToDate)
        XCTAssertEqual(commands, ["check"])
    }

    func testFailedBuildIsNotReadyAndCanBeRetried() async {
        var buildStatus: Int32 = 1
        let updater = AppUpdater(isAvailable: true) { $0 == "check" ? 10 : buildStatus }
        await updater.checkForUpdate()
        XCTAssertEqual(updater.state, .failed("새 버전을 빌드하지 못했습니다."))
        buildStatus = 0
        await updater.checkForUpdate()
        XCTAssertEqual(updater.state, .ready)
    }

    func testUnavailableAppRunsNothing() async {
        let updater = AppUpdater(isAvailable: false) { _ in XCTFail("must not run"); return 0 }
        await updater.checkForUpdate()
        XCTAssertEqual(updater.state, .idle)
    }
}
