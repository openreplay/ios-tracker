import Foundation

typealias ORAnalyticsItem = [String: Any]

/// Sends a JSON body to `/v1/sdk/i` and reports the HTTP status, or nil when
/// there was no session or no response.
typealias ORAnalyticsSend = (_ body: Data, _ completion: @escaping (Int?) -> Void) -> Void

/// The queue `ORAnalyticsBatcher` drains; a class so a send in flight also
/// takes what is queued meanwhile.
final class ORAnalyticsQueue {
    var userActions: [ORAnalyticsItem] = []
    var events: [ORAnalyticsItem] = []

    var isEmpty: Bool { userActions.isEmpty && events.isEmpty }
}

/// Queues events and user actions and sends them to `/v1/sdk/i`. Port of
/// batcher.ts in the web tracker's analytics module, by way of the Flutter SDK.
///
/// Not thread-safe: every call must be made on `queue`, which the send
/// completion also returns to.
final class ORAnalyticsBatcher {
    static let autosendInterval: TimeInterval = 5
    static let maxQueued = 1000
    static let minBodyBytes = 1024

    /// Ingest rejects a body over `BEACON_SIZE_LIMIT` (1 MB by default, counted
    /// after gzip is undone). Halved on a 413 from a server set lower.
    private(set) var maxBodyBytes: Int

    private let queue: DispatchQueue
    private let send: ORAnalyticsSend
    let pending = ORAnalyticsQueue()
    private var timer: DispatchSourceTimer?
    private var inFlight = false
    private var idleWaiters: [() -> Void] = []
    /// Bumped by start() and stop(), so the final send of a stop() ends at the
    /// next start().
    private var runId = 0

    /// Between the tracker's start and stop.
    private(set) var running = false

    /// Set during a cold start: its session is not recorded, so the backend
    /// would drop anything sent under its token.
    var holding = false

    init(queue: DispatchQueue, send: @escaping ORAnalyticsSend, maxBodyBytes: Int = 900 * 1024) {
        self.queue = queue
        self.send = send
        self.maxBodyBytes = maxBodyBytes
    }

    func addUserAction(_ action: ORAnalyticsItem) {
        pending.userActions.append(action)
        Self.trim(&pending.userActions)
    }

    func addEvent(_ event: ORAnalyticsItem) {
        pending.events.append(event)
        Self.trim(&pending.events)
    }

    func start() {
        running = true
        runId += 1
        timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.autosendInterval, repeating: Self.autosendInterval, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in self?.flush() }
        timer.resume()
        self.timer = timer
    }

    /// Sends what is queued under the session that is ending, then sends
    /// nothing until the next start().
    func stop() {
        timer?.cancel()
        timer = nil
        running = false
        runId += 1
        let id = runId
        // A send in flight ends after its current batch; the rest goes out after it.
        whenIdle { [weak self] in
            guard let self = self, self.runId == id, !self.holding, !self.pending.isEmpty else { return }
            self.inFlight = true
            self.sendLoop(self.pending, canSend: { [weak self] in self.map { $0.runId == id && !$0.holding } ?? false }) { [weak self] in
                self?.endFlight()
            }
        }
    }

    /// One send at a time, so a failed batch can go back to the front of the
    /// queue without overtaking anything queued after it. A send in flight
    /// also takes what is queued meanwhile; `completion` runs once it is done.
    func flush(_ completion: (() -> Void)? = nil) {
        if inFlight {
            if let completion = completion { idleWaiters.append(completion) }
            return
        }
        guard running, !holding, !pending.isEmpty else {
            completion?()
            return
        }
        inFlight = true
        sendLoop(pending, canSend: { [weak self] in self.map { $0.running && !$0.holding } ?? false }) { [weak self] in
            self?.endFlight()
            completion?()
        }
    }

    /// Logout: what is queued now goes out under the current session, and what
    /// is queued from here on waits for `holding` to be lifted. The cut is made
    /// when this is called; `completion` runs once that send settles.
    func sendQueuedAndHold(_ completion: @escaping () -> Void) {
        let cut = ORAnalyticsQueue()
        cut.userActions = pending.userActions
        cut.events = pending.events
        pending.userActions.removeAll()
        pending.events.removeAll()
        holding = true
        whenIdle { [weak self] in
            guard let self = self else { return }
            self.inFlight = true
            self.sendLoop(cut, canSend: { true }) {
                // Not delivered: better under the next session than not at all.
                self.pending.userActions.insert(contentsOf: cut.userActions, at: 0)
                self.pending.events.insert(contentsOf: cut.events, at: 0)
                Self.trim(&self.pending.userActions)
                Self.trim(&self.pending.events)
                self.endFlight()
                completion()
            }
        }
    }

    private func whenIdle(_ block: @escaping () -> Void) {
        if inFlight {
            idleWaiters.append { [weak self] in self?.whenIdle(block) }
        } else {
            block()
        }
    }

    private func endFlight() {
        inFlight = false
        let waiters = idleWaiters
        idleWaiters.removeAll()
        waiters.forEach { $0() }
    }

    private func sendLoop(_ q: ORAnalyticsQueue, canSend: @escaping () -> Bool, done: @escaping () -> Void) {
        guard canSend(), !q.isEmpty else {
            done()
            return
        }
        q.userActions = squashUserActions(q.userActions)

        // Items from the front while the body stays under the limit, and at
        // least one, so an oversized item cannot block the queue.
        var size = 0
        func take(_ items: [ORAnalyticsItem]) -> (count: Int, bytes: [Data]) {
            var count = 0
            var out: [Data] = []
            for item in items {
                // Values are made JSON-safe when queued; anything else would
                // raise in JSONSerialization, so it is skipped.
                guard JSONSerialization.isValidJSONObject(item),
                      let bytes = try? JSONSerialization.data(withJSONObject: item) else {
                    count += 1
                    continue
                }
                if size > 0 && size + bytes.count > maxBodyBytes { break }
                size += bytes.count + 1
                out.append(bytes)
                count += 1
            }
            return (count, out)
        }

        let actions = take(q.userActions)
        // Events wait until every user action before them has gone out.
        let events = actions.count == q.userActions.count ? take(q.events) : (count: 0, bytes: [])
        let sentActions = Array(q.userActions.prefix(actions.count))
        let sentEvents = Array(q.events.prefix(events.count))
        q.userActions.removeFirst(sentActions.count)
        q.events.removeFirst(sentEvents.count)

        send(Self.body(actions.bytes, events.bytes)) { [weak self] status in
            guard let self = self else { return }
            self.queue.async {
                func requeue() {
                    q.userActions.insert(contentsOf: sentActions, at: 0)
                    q.events.insert(contentsOf: sentEvents, at: 0)
                    Self.trim(&q.userActions)
                    Self.trim(&q.events)
                }
                if let status = status, (200...299).contains(status) {
                    self.sendLoop(q, canSend: canSend, done: done)
                    return
                }
                let items = sentActions.count + sentEvents.count
                if status == 413 && items > 1 && self.maxBodyBytes > Self.minBodyBytes {
                    self.maxBodyBytes /= 2
                    requeue()
                    self.sendLoop(q, canSend: canSend, done: done)
                    return
                }
                if let status = status, !Self.isRetryable(status) {
                    DebugUtils.error("analytics batch rejected (\(status)), dropped")
                    self.sendLoop(q, canSend: canSend, done: done)
                    return
                }
                requeue()
                done()
            }
        }
    }

    static func body(_ actions: [Data], _ events: [Data]) -> Data {
        var body = Data(#"{"data":{"user_actions":["#.utf8)
        func list(_ items: [Data]) {
            for (i, item) in items.enumerated() {
                if i > 0 { body.append(UInt8(ascii: ",")) }
                body.append(item)
            }
        }
        list(actions)
        body.append(contentsOf: Array(#"],"events":["#.utf8))
        list(events)
        body.append(contentsOf: Array("]}}".utf8))
        return body
    }

    /// 401 is retried: the tracker opens a new session and the batch goes out
    /// under its token.
    static func isRetryable(_ status: Int) -> Bool {
        status == 401 || status == 429 || status >= 500
    }

    private static func trim(_ queue: inout [ORAnalyticsItem]) {
        guard queue.count > maxQueued else { return }
        queue.removeFirst(queue.count - maxQueued)
        DebugUtils.error("analytics queue full, oldest entries dropped")
    }
}

/// Merges user actions of the same type and user between identity actions,
/// so a burst of `set` calls goes out as one. Port of `dedupePeopleEvents`.
func squashUserActions(_ actions: [ORAnalyticsItem]) -> [ORAnalyticsItem] {
    var out: [ORAnalyticsItem] = []
    var part: [ORAnalyticsItem] = []
    for action in actions {
        if action["type"] as? String == "identity" {
            out.append(contentsOf: squash(part))
            out.append(action)
            part.removeAll()
        } else {
            part.append(action)
        }
    }
    out.append(contentsOf: squash(part))
    return out
}

private func squash(_ actions: [ORAnalyticsItem]) -> [ORAnalyticsItem] {
    var squashed: [ORAnalyticsItem] = []
    // Keyed by user as well: merging actions aimed at different users would
    // misattribute them.
    var indexByKey: [String: Int] = [:]
    for action in actions {
        let type = action["type"] as? String ?? ""
        let key = "\(type)|\(action["user_id"] as? String ?? "")"
        // Merging moves this action back to where the earlier one was queued, so
        // it is skipped when something in between touches the same keys.
        guard let prevIndex = indexByKey[key], !touchedAfter(squashed, prevIndex, action) else {
            indexByKey[key] = squashed.count
            squashed.append(action)
            continue
        }
        let prev = payload(of: squashed[prevIndex])
        let next = payload(of: action)
        var merged: [String: Any]
        switch type {
        case "increment_property":
            merged = [:]
            for k in Set(prev.keys).union(next.keys) {
                merged[k] = addNumbers(prev[k], next[k])
            }
        case "set_property_once":
            // The backend keeps the first value for a key.
            merged = next.merging(prev) { _, first in first }
        default:
            merged = prev.merging(next) { _, last in last }
        }
        var updated = action
        updated["payload"] = merged
        squashed[prevIndex] = updated
    }
    return squashed
}

private func touchedAfter(_ actions: [ORAnalyticsItem], _ index: Int, _ action: ORAnalyticsItem) -> Bool {
    let keys = payload(of: action).keys
    let user = action["user_id"] as? String ?? ""
    for other in actions[(index + 1)...] {
        guard (other["user_id"] as? String ?? "") == user else { continue }
        guard let otherPayload = other["payload"] as? [String: Any] else { return true }
        if keys.contains(where: { otherPayload[$0] != nil }) { return true }
    }
    return false
}

private func payload(of action: ORAnalyticsItem) -> [String: Any] {
    action["payload"] as? [String: Any] ?? [:]
}

private func addNumbers(_ a: Any?, _ b: Any?) -> NSNumber {
    func value(_ x: Any?) -> NSNumber { x as? NSNumber ?? 0 }
    let l = value(a), r = value(b)
    if CFNumberIsFloatType(l) || CFNumberIsFloatType(r) {
        return NSNumber(value: l.doubleValue + r.doubleValue)
    }
    return NSNumber(value: l.int64Value + r.int64Value)
}
