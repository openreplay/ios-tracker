import XCTest
@testable import OpenReplay

/// Records what would go to `/v1/sdk/i` and answers with queued statuses
/// (200 once they run out).
private final class FakeIngest {
    var sent: [[String: Any]] = []
    var bodySizes: [Int] = []
    var statuses: [Int?] = []
    /// Answers 413 to bodies over this size.
    var limit: Int?
    /// Holds the next send's completion in `deferred` instead of answering.
    var deferNext = false
    var deferred: ((Int?) -> Void)?

    lazy var send: ORAnalyticsSend = { [unowned self] body, completion in
        if let limit = self.limit, body.count > limit {
            completion(413)
            return
        }
        let status = self.statuses.isEmpty ? 200 : self.statuses.removeFirst()
        self.bodySizes.append(body.count)
        let json = try! JSONSerialization.jsonObject(with: body) as! [String: Any]
        self.sent.append(json["data"] as! [String: Any])
        if self.deferNext {
            self.deferNext = false
            self.deferred = completion
            return
        }
        completion(status)
    }

    func eventNames() -> [[String]] {
        sent.map { ($0["events"] as! [[String: Any]]).map { $0["name"] as! String } }
    }
}

private func action(_ type: String, _ payload: [String: Any], _ user: String = "u") -> ORAnalyticsItem {
    ["type": type, "user_id": user, "payload": payload]
}

final class SquashUserActionsTests: XCTestCase {
    func testMergesABurstOfTheSameActionForOneUser() {
        let out = squashUserActions([
            action("set_property", ["a": 1, "b": 1]),
            action("set_property", ["b": 2]),
            action("set_property_once", ["c": 1]),
            action("set_property_once", ["c": 2, "d": 2]),
            action("increment_property", ["n": 1]),
            action("increment_property", ["n": 2, "m": 1]),
        ])
        XCTAssertEqual(out.map { $0["payload"] as! NSDictionary }, [
            ["a": 1, "b": 2],
            ["c": 1, "d": 2],
            ["n": 3, "m": 1],
        ])
    }

    func testKeepsOrderWhenSomethingInBetweenTouchesTheSameKey() {
        let out = squashUserActions([
            action("set_property", ["a": 1]),
            action("increment_property", ["a": 1]),
            action("set_property", ["a": 5]),
        ])
        XCTAssertEqual(out.map { $0["payload"] as! NSDictionary }, [["a": 1], ["a": 1], ["a": 5]])
    }

    func testDoesNotMergeAcrossUsersOrIdentityActions() {
        let out = squashUserActions([
            action("set_property", ["a": 1], "u1"),
            action("set_property", ["a": 2], "u2"),
            ["type": "identity", "user_id": "u1"],
            action("set_property", ["a": 3], "u1"),
        ])
        XCTAssertEqual(out.map { "\($0["type"]!) \($0["user_id"]!)" }, [
            "set_property u1", "set_property u2", "identity u1", "set_property u1",
        ])
    }

    func testFractionalIncrementsStayFractional() {
        let out = squashUserActions([
            action("increment_property", ["n": 1]),
            action("increment_property", ["n": 0.5]),
        ])
        XCTAssertEqual((out[0]["payload"] as! [String: Any])["n"] as? Double, 1.5)
    }
}

final class ORAnalyticsBatcherTests: XCTestCase {
    private var ingest: FakeIngest!
    private var queue: DispatchQueue!
    private var batcher: ORAnalyticsBatcher!

    override func setUp() {
        super.setUp()
        ingest = FakeIngest()
        queue = DispatchQueue(label: "test.analytics")
        makeBatcher()
    }

    private func makeBatcher(maxBodyBytes: Int = 900 * 1024) {
        batcher = ORAnalyticsBatcher(queue: queue, send: ingest.send, maxBodyBytes: maxBodyBytes)
        queue.sync { batcher.start() }
    }

    override func tearDown() {
        queue.sync { batcher.stop() }
        super.tearDown()
    }

    private func add(_ names: String...) {
        queue.sync { names.forEach { batcher.addEvent(["name": $0]) } }
    }

    private func flush() {
        let done = expectation(description: "flush")
        queue.async { self.batcher.flush { done.fulfill() } }
        wait(for: [done], timeout: 5)
    }

    func testAFailedSendGoesBackAheadOfWhatWasQueuedSince() {
        add("a")
        ingest.statuses = [nil]
        flush()
        add("b")
        flush()
        XCTAssertEqual(ingest.eventNames(), [["a"], ["a", "b"]])
    }

    func testA401IsKeptForTheNextSessionA400IsDropped() {
        add("a")
        ingest.statuses = [401, 400]
        flush()
        flush()
        flush()
        XCTAssertEqual(ingest.eventNames(), [["a"], ["a"]])
    }

    func testALogoutCutSendsWhatWasQueuedBeforeItAndHoldsTheRest() {
        add("a", "b")
        let cut = expectation(description: "cut")
        queue.sync {
            batcher.sendQueuedAndHold { cut.fulfill() }
            batcher.addEvent(["name": "c"])
        }
        wait(for: [cut], timeout: 5)
        flush()
        XCTAssertEqual(ingest.eventNames(), [["a", "b"]])
        queue.sync { batcher.holding = false }
        flush()
        XCTAssertEqual(ingest.eventNames(), [["a", "b"], ["c"]])
    }

    func testALogoutCutThatFailsGoesOutWithTheNextSession() {
        add("a")
        ingest.statuses = [nil]
        let cut = expectation(description: "cut")
        queue.sync {
            batcher.sendQueuedAndHold { cut.fulfill() }
            batcher.addEvent(["name": "b"])
        }
        wait(for: [cut], timeout: 5)
        queue.sync { batcher.holding = false }
        flush()
        XCTAssertEqual(ingest.eventNames(), [["a"], ["a", "b"]])
    }

    func testHoldsEverythingDuringAColdStart() {
        queue.sync { batcher.holding = true }
        add("a")
        flush()
        XCTAssertTrue(ingest.sent.isEmpty)
        queue.sync { batcher.holding = false }
        flush()
        XCTAssertEqual(ingest.sent.count, 1)
    }

    func testSendsNothingWhileStopped() {
        queue.sync { batcher.stop() }
        add("a")
        flush()
        XCTAssertTrue(ingest.sent.isEmpty)
        queue.sync { batcher.start() }
        flush()
        XCTAssertEqual(ingest.eventNames(), [["a"]])
    }

    func testStopSendsWhatIsQueuedEvenWithASendInFlight() {
        add("a")
        ingest.deferNext = true
        queue.sync { batcher.flush() }
        add("b")
        queue.sync { batcher.stop() }
        ingest.deferred?(200)
        queue.sync {}
        queue.sync {}
        XCTAssertEqual(ingest.eventNames(), [["a"], ["b"]])
    }

    func testSplitsTheQueueByBodySizeKeepingOrder() {
        makeBatcher(maxBodyBytes: 200)
        let names = (0..<60).map { "e\($0)" }
        queue.sync { names.forEach { batcher.addEvent(["name": $0]) } }
        flush()
        XCTAssertGreaterThan(ingest.sent.count, 1)
        XCTAssertTrue(ingest.bodySizes.allSatisfy { $0 <= 200 + 40 }, "\(ingest.bodySizes)")
        XCTAssertEqual(ingest.eventNames().flatMap { $0 }, names)
    }

    func testA413HalvesTheRequestSizeInsteadOfDropping() {
        ingest.limit = 2000
        let names = (0..<300).map { "e\($0)" }
        queue.sync { names.forEach { batcher.addEvent(["name": $0]) } }
        flush()
        XCTAssertGreaterThan(ingest.sent.count, 1)
        XCTAssertEqual(ingest.eventNames().flatMap { $0 }, names)
    }

    func testKeepsTheNewestEntriesWhenTheQueueIsFull() {
        queue.sync { batcher.holding = true }
        queue.sync { (0..<1005).forEach { batcher.addEvent(["name": "e\($0)"]) } }
        queue.sync { batcher.holding = false }
        flush()
        let names = ingest.eventNames().flatMap { $0 }
        XCTAssertEqual(names.count, 1000)
        XCTAssertEqual(names.first, "e5")
    }
}

final class ORAnalyticsKitTests: XCTestCase {
    private var ingest: FakeIngest!
    private var suiteName: String!
    private var storage: UserDefaults!
    private var analytics: ORAnalytics!
    private var deviceIDResets = 0

    override func setUp() {
        super.setUp()
        ingest = FakeIngest()
        suiteName = "ORAnalyticsKitTests-\(UUID().uuidString)"
        storage = UserDefaults(suiteName: suiteName)
        analytics = makeAnalytics()
    }

    override func tearDown() {
        analytics.trackerStopped()
        analytics.queue.sync {}
        storage.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func makeAnalytics() -> ORAnalytics {
        let analytics = ORAnalytics(send: ingest.send, storage: storage)
        analytics.newDeviceID = { [weak self] in self?.deviceIDResets += 1 }
        return analytics
    }

    private func flushed() -> [String: Any] {
        let done = expectation(description: "flush")
        analytics.flush { done.fulfill() }
        wait(for: [done], timeout: 5)
        return ingest.sent.last ?? [:]
    }

    func testEventsCarrySuperPropertiesUnderTheirOwn() {
        analytics.trackerStarted(holding: false)
        analytics.events.register(["plan": "pro", "os": "spoofed"])
        analytics.track("purchase", properties: [
            "plan": "team",
            "amount": 10,
            "at": Date(timeIntervalSince1970: 1767225600),
            "nan": Double.nan,
            "missing": Optional<String>.none as Any,
        ])
        let event = (flushed()["events"] as! [[String: Any]]).first!
        XCTAssertEqual(event["name"] as? String, "purchase")
        XCTAssertEqual(event["payload"] as? NSDictionary, [
            "plan": "team",
            "amount": 10,
            "at": "2026-01-01T00:00:00.000Z",
            "nan": "nan",
            "missing": NSNull(),
        ])
        XCTAssertNotNil(event["timestamp"] as? Int64)
        XCTAssertEqual(analytics.events.superProperties as NSDictionary, ["plan": "pro"])
    }

    func testSuperPropertiesAreKeptAcrossLaunches() {
        analytics.events.register(["a": 1, "b": 2])
        analytics.events.registerOnce(["b": 9, "c": 3])
        analytics.events.unregister(["a"])
        XCTAssertEqual(analytics.events.superProperties as NSDictionary, ["b": 2, "c": 3])

        let relaunched = makeAnalytics()
        XCTAssertEqual(relaunched.events.superProperties as NSDictionary, ["b": 2, "c": 3])
    }

    func testEventsTrackedBeforeTheSessionStartsAreSentOnceItDoes() {
        analytics.track("early")
        XCTAssertTrue(flushed().isEmpty)
        analytics.trackerStarted(holding: false)
        _ = flushed()
        XCTAssertEqual(ingest.eventNames(), [["early"]])
    }

    func testProfileChangesNeedAnIdentifiedUser() {
        analytics.trackerStarted(holding: false)
        analytics.people.set(["name": "nobody"])
        analytics.identify("team/alice")
        analytics.people.set(["email": "a@example.com", "name": "Alice"])
        analytics.people.setOnce(["first_seen": "today"])
        analytics.people.increment("logins")
        analytics.people.increment("logins", by: 2)
        let actions = flushed()["user_actions"] as! [[String: Any]]
        XCTAssertEqual(actions.map { $0["type"] as! String }, [
            "identity", "set_property", "set_property_once", "increment_property",
        ])
        XCTAssertNil(actions[0]["payload"])
        XCTAssertEqual(actions[1]["payload"] as? NSDictionary, ["email": "a@example.com", "name": "Alice"])
        XCTAssertEqual(actions[2]["payload"] as? NSDictionary, ["first_seen": "today"])
        XCTAssertEqual(actions[3]["payload"] as? NSDictionary, ["logins": 3])
        XCTAssertTrue(actions.allSatisfy { $0["user_id"] as? String == "team_alice" })
        XCTAssertEqual(analytics.people.userId, "team_alice")
    }

    func testProfileKeysGoOutAsGivenEventKeysFollowTheWebFilters() {
        analytics.trackerStarted(holding: false)
        analytics.identify("alice")
        analytics.track("e", properties: ["platform": "x", "timestamp": 1, "a": 1])
        analytics.people.set(["platform": "partner", "timestamp": 1])
        analytics.events.registerOnce(["timestamp": 1, "b": 2])
        analytics.events.unregister(["timestamp"])
        let data = flushed()
        let set = (data["user_actions"] as! [[String: Any]]).first { $0["type"] as? String == "set_property" }!
        XCTAssertEqual(set["payload"] as? NSDictionary, ["platform": "partner", "timestamp": 1])
        XCTAssertEqual((data["events"] as! [[String: Any]]).first?["payload"] as? NSDictionary, ["timestamp": 1, "a": 1])
        XCTAssertEqual(analytics.events.superProperties as NSDictionary, ["b": 2])
    }

    func testIdentifySetsTheSessionUserUnlessItCameFromTheTracker() {
        var sessionUserIDs: [String] = []
        analytics.sendUserID = { sessionUserIDs.append($0) }
        analytics.identify("a/b")
        analytics.identifyFromTracker("c")
        analytics.queue.sync {}
        XCTAssertEqual(sessionUserIDs, ["a_b"])
        XCTAssertEqual(analytics.people.userId, "c")
    }

    func testResetForgetsTheUserAndTheSuperProperties() {
        analytics.trackerStarted(holding: false)
        analytics.identify("alice")
        analytics.events.register(["plan": "pro"])
        analytics.reset()
        XCTAssertNil(analytics.people.userId)
        XCTAssertTrue(analytics.events.superProperties.isEmpty)
        XCTAssertEqual(deviceIDResets, 1)
    }

    func testResetCutsTheQueueAndHoldsTheRestForTheNextSession() {
        let switched = expectation(description: "onReset")
        analytics.onReset = { switched.fulfill() }
        analytics.shouldSwitchSession = { $0 }
        analytics.trackerStarted(holding: false)
        analytics.identify("alice")
        analytics.track("before")
        analytics.reset()
        analytics.track("after")
        wait(for: [switched], timeout: 5)
        XCTAssertEqual(ingest.eventNames(), [["before"]])

        analytics.trackerStopped()
        analytics.trackerStarted(holding: false)
        _ = flushed()
        XCTAssertEqual(ingest.eventNames(), [["before"], ["after"]])
    }

    func testResetMarksTheLogoutBeforeAnUserIDCanBeSet() {
        let lock = NSLock()
        var calls: [String] = []
        func log(_ call: String) {
            lock.lock()
            calls.append(call)
            lock.unlock()
        }
        analytics.willReset = { log("willReset") }
        analytics.shouldSwitchSession = { ready in
            log("decide \(ready)")
            return false
        }
        analytics.sendUserID = { log("user \($0)") }
        analytics.trackerStarted(holding: false)
        analytics.reset()
        lock.lock()
        XCTAssertEqual(calls.first, "willReset", "reset() marks the logout before it returns")
        lock.unlock()
        analytics.identify("bob")
        analytics.queue.sync {}
        XCTAssertEqual(calls, ["willReset", "decide true", "user bob"])
    }

    func testResetDuringAColdStartDoesNotEndTheSession() {
        analytics.onReset = { XCTFail("a cold session is not ended") }
        analytics.shouldSwitchSession = { $0 }
        analytics.hold()
        analytics.trackerStarted(holding: true)
        analytics.track("a")
        analytics.reset()
        XCTAssertTrue(flushed().isEmpty)
        analytics.release()
        _ = flushed()
        XCTAssertEqual(ingest.eventNames(), [["a"]])
    }
}
