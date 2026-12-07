import Foundation
import XCTest

@testable import LocalAgentCore

final class InstanceLockTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private var lockURL: URL { directory.appendingPathComponent("scheduler.lock") }

    func testOnlyOneHolderAtATime() {
        let first = InstanceLock(url: lockURL)
        let second = InstanceLock(url: lockURL)
        XCTAssertTrue(first.tryAcquire())
        XCTAssertFalse(second.tryAcquire(), "a second copy must not run scheduled tasks too")
        XCTAssertTrue(first.isHeld)
        XCTAssertFalse(second.isHeld)
    }

    func testTheOtherHolderTakesOverAfterRelease() {
        let first = InstanceLock(url: lockURL)
        let second = InstanceLock(url: lockURL)
        XCTAssertTrue(first.tryAcquire())
        first.release()
        XCTAssertFalse(first.isHeld)
        XCTAssertTrue(second.tryAcquire())
        XCTAssertFalse(first.tryAcquire())
    }

    func testTheLockIsReleasedWhenItsOwnerGoesAway() {
        var first: InstanceLock? = InstanceLock(url: lockURL)
        XCTAssertEqual(first?.tryAcquire(), true)
        first = nil
        XCTAssertTrue(InstanceLock(url: lockURL).tryAcquire())
    }

    func testAcquiringAgainKeepsTheLock() {
        let lock = InstanceLock(url: lockURL)
        XCTAssertTrue(lock.tryAcquire())
        XCTAssertTrue(lock.tryAcquire())
        XCTAssertFalse(InstanceLock(url: lockURL).tryAcquire())
    }

    func testAMissingFolderMeansNoLock() {
        let lock = InstanceLock(url: directory.appendingPathComponent("missing/scheduler.lock"))
        XCTAssertFalse(lock.tryAcquire())
        XCTAssertFalse(lock.isHeld)
    }
}
