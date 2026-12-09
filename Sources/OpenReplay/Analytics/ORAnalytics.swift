import UIKit

/// `/` would break the profile URL. Same as `safeUserID` in the web tracker,
/// which applies it to `setUserID()` and `identify()` alike.
func safeUserID(_ id: String) -> String {
    id.replacingOccurrences(of: "/", with: "_")
}

/// Product analytics: custom events with super properties, and user profiles.
/// Same API and payloads as the web tracker's `tracker.analytics`.
///
/// Sent to `/v1/sdk/i` under the current session's token. Calls made before
/// the session starts are queued until it is running. Safe to call from any
/// thread.
@objc public final class ORAnalytics: NSObject {
    /// Custom events and super properties.
    @objc public let events: ORAnalyticsEvents
    /// The identified user and their profile properties.
    @objc public let people: ORAnalyticsPeople

    let queue: DispatchQueue
    let batcher: ORAnalyticsBatcher
    private var backgroundObserver: NSObjectProtocol?

    /// Called on the caller's thread when `reset()` is called, before anything
    /// else can set a user ID.
    var willReset: (() -> Void)?
    /// Called on `queue`: whether `reset()` ends the running session.
    /// `analyticsReady` is false when nothing is being sent (stopped, or a cold start).
    var shouldSwitchSession: ((_ analyticsReady: Bool) -> Bool)?
    /// The tracker's part of `reset()`: moving recording to a new session.
    /// Called on `queue` once what was queued before the reset has been sent.
    var onReset: (() -> Void)?
    /// How `identify()` sets the session's user ID.
    var sendUserID: ((String) -> Void)?
    /// Starts a new device id for the sessions that follow.
    var newDeviceID: () -> Void = { ORUserDefaults.shared.userUUID = UUID().uuidString }

    init(send: ORAnalyticsSend? = nil,
         storage: UserDefaults? = UserDefaults(suiteName: "io.orenreplay.openreplaytr-defaults"),
         maxBodyBytes: Int = 900 * 1024) {
        let queue = DispatchQueue(label: "com.openreplay.analytics", qos: .utility)
        let batcher = ORAnalyticsBatcher(
            queue: queue,
            send: send ?? { body, completion in NetworkManager.shared.sendAnalytics(body: body, completion: completion) },
            maxBodyBytes: maxBodyBytes
        )
        self.queue = queue
        self.batcher = batcher
        self.events = ORAnalyticsEvents(queue: queue, batcher: batcher, storage: storage)
        self.people = ORAnalyticsPeople(queue: queue, batcher: batcher)
        super.init()
        people.owner = self
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.flush()
        }
    }

    deinit {
        if let observer = backgroundObserver { NotificationCenter.default.removeObserver(observer) }
    }

    /// Shortcut for `events.track(_:properties:sendImmediately:)`.
    @objc public func track(_ name: String, properties: [String: Any]? = nil, sendImmediately: Bool = false) {
        events.track(name, properties: properties, sendImmediately: sendImmediately)
    }

    /// Shortcut for `people.identify(_:)`.
    @objc public func identify(_ userId: String) {
        people.identify(userId)
    }

    /// Logout: forgets the user and the super properties, and starts a new
    /// device id.
    ///
    /// The backend attributes events to the session's user, so a running
    /// session is ended: what was queued so far goes out with it, and the rest
    /// of the run is recorded as a new, anonymous session.
    @objc public func reset() {
        willReset?()
        queue.async {
            self.people.resetOnQueue(hard: true)
            self.events.resetOnQueue()
            // Not recording (stopped, or a cold start): there is no session of
            // this user to end, and the queue waits for the next one.
            // Asked every time: the tracker counts the resets it is waiting on.
            let switching = self.shouldSwitchSession?(self.batcher.running && !self.batcher.holding) ?? false
            guard switching, let onReset = self.onReset else {
                self.batcher.flush()
                return
            }
            self.batcher.sendQueuedAndHold(onReset)
        }
    }

    // MARK: Tracker hooks

    /// A session started; `holding` for a cold start, whose session is not kept.
    func trackerStarted(holding: Bool) {
        queue.async {
            self.batcher.holding = holding
            self.batcher.start()
            self.batcher.flush()
        }
    }

    /// Before a cold start asks for its session: the token it installs must
    /// not carry anything.
    func hold() {
        queue.async { self.batcher.holding = true }
    }

    /// A cold start was promoted to a recorded session, or a logout kept the
    /// session after all.
    func release() {
        queue.async {
            self.batcher.holding = false
            self.batcher.flush()
        }
    }

    func trackerStopped() {
        queue.async { self.batcher.stop() }
    }

    func flush(_ completion: (() -> Void)? = nil) {
        queue.async { self.batcher.flush(completion) }
    }

    /// From `Openreplay.setUserID`, which sends the user ID message itself.
    func identifyFromTracker(_ userId: String) {
        people.identify(userId, fromTracker: true)
    }
}

/// Custom events, and super properties added to every event.
@objc public final class ORAnalyticsEvents: NSObject {
    static let storageKey = "analyticsSuperProperties"

    private let queue: DispatchQueue
    private let batcher: ORAnalyticsBatcher
    private let storage: UserDefaults?
    /// Read on first use, on `queue`.
    private lazy var properties: [String: Any] = load()

    init(queue: DispatchQueue, batcher: ORAnalyticsBatcher, storage: UserDefaults?) {
        self.queue = queue
        self.batcher = batcher
        self.storage = storage
    }

    /// Current super properties.
    @objc public var superProperties: [String: Any] {
        queue.sync { properties }
    }

    /// Queues an event. `properties` are merged over the super properties;
    /// values that are not JSON are sent as their description.
    ///
    /// `sendImmediately` sends the queue now instead of on the next 5 s tick.
    @objc public func track(_ name: String, properties: [String: Any]? = nil, sendImmediately: Bool = false) {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            DebugUtils.error("analytics: track() needs an event name")
            return
        }
        let own = cleanProperties(properties, drop: defaultKeys)
        let timestamp = nowMillis()
        queue.async {
            self.batcher.addEvent([
                "name": name,
                "payload": self.properties.merging(own) { _, event in event },
                "timestamp": timestamp,
            ])
            if sendImmediately { self.batcher.flush() }
        }
    }

    /// Adds super properties, overwriting existing ones. They are kept across
    /// app launches.
    @objc public func register(_ properties: [String: Any]) {
        let clean = cleanProperties(properties, drop: defaultKeys)
        guard !clean.isEmpty else { return }
        change { $0.merge(clean) { _, new in new } }
    }

    /// Adds the super properties that are not set yet.
    @objc public func registerOnce(_ properties: [String: Any]) {
        let clean = cleanProperties(properties, drop: defaultKeys.union(reservedKeys))
        guard !clean.isEmpty else { return }
        change { $0.merge(clean) { old, _ in old } }
    }

    /// Removes super properties.
    @objc public func unregister(_ keys: [String]) {
        let list = keys.filter { !reservedKeys.contains($0) }
        guard !list.isEmpty else { return }
        change { props in list.forEach { props.removeValue(forKey: $0) } }
    }

    /// Removes all super properties.
    @objc public func reset() {
        queue.async { self.resetOnQueue() }
    }

    func resetOnQueue() {
        properties.removeAll()
        save()
    }

    private func change(_ change: @escaping (inout [String: Any]) -> Void) {
        queue.async {
            change(&self.properties)
            self.save()
        }
    }

    private func load() -> [String: Any] {
        guard let raw = storage?.string(forKey: Self.storageKey), let data = raw.data(using: .utf8) else { return [:] }
        guard let stored = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            DebugUtils.error("analytics: stored super properties are not a JSON object, ignored")
            return [:]
        }
        return stored
    }

    private func save() {
        guard let data = try? JSONSerialization.data(withJSONObject: properties),
              let raw = String(data: data, encoding: .utf8) else { return }
        storage?.set(raw, forKey: Self.storageKey)
    }
}

/// The identified user and their profile.
///
/// `email`, `name`, `first_name`, `last_name`, `phone` and `avatar` fill the
/// matching profile fields; other keys become custom user properties.
@objc public final class ORAnalyticsPeople: NSObject {
    private let queue: DispatchQueue
    private let batcher: ORAnalyticsBatcher
    weak var owner: ORAnalytics?
    private var currentUserId: String?

    init(queue: DispatchQueue, batcher: ORAnalyticsBatcher) {
        self.queue = queue
        self.batcher = batcher
    }

    /// The identified user, or nil.
    @objc public var userId: String? {
        queue.sync { currentUserId }
    }

    /// Binds this device and its events to `userId`, and sets it as the
    /// session's user ID. Call `ORAnalytics.reset()` on logout.
    @objc public func identify(_ userId: String) {
        identify(userId, fromTracker: false)
    }

    func identify(_ rawUserId: String, fromTracker: Bool) {
        let userId = safeUserID(rawUserId)
        guard !userId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            DebugUtils.error("analytics: identify() needs a user id")
            return
        }
        let timestamp = nowMillis()
        queue.async {
            if let current = self.currentUserId, current != userId { self.resetOnQueue(hard: false) }
            self.currentUserId = userId
            if !fromTracker { self.owner?.sendUserID?(userId) }
            self.batcher.addUserAction(["type": "identity", "user_id": userId, "timestamp": timestamp])
        }
    }

    /// Sets profile properties, overwriting existing ones.
    @objc public func set(_ properties: [String: Any]) {
        action("set_property", cleanProperties(properties))
    }

    /// Sets profile properties that are not set yet.
    @objc public func setOnce(_ properties: [String: Any]) {
        action("set_property_once", cleanProperties(properties))
    }

    /// Adds `by` (negative to subtract) to a numeric profile property.
    @objc public func increment(_ key: String, by: Double = 1) {
        guard by.isFinite else { return }
        let value: Any = by.rounded() == by && abs(by) < 1e15 ? Int64(by) : by
        action("increment_property", cleanProperties([key: value]))
    }

    // Profile keys are not filtered: the web SDK sends them all, and the
    // backend keeps any key as a custom property.

    /// Forgets the identified user. `hard` also starts a new device id, used
    /// from the next session on.
    @objc public func reset(hard: Bool = false) {
        queue.async { self.resetOnQueue(hard: hard) }
    }

    func resetOnQueue(hard: Bool) {
        currentUserId = nil
        if hard { owner?.newDeviceID() }
    }

    private func action(_ type: String, _ payload: [String: Any]) {
        let timestamp = nowMillis()
        queue.async {
            guard let userId = self.currentUserId else {
                // The backend drops profile changes that carry no user.
                DebugUtils.error("analytics: call identify() before people.\(type)")
                return
            }
            guard !payload.isEmpty else { return }
            self.batcher.addUserAction([
                "type": type,
                "user_id": userId,
                "payload": payload,
                "timestamp": timestamp,
            ])
        }
    }
}

/// Keys the web SDK fills in itself. Event and super property values for them
/// are dropped on every platform, so they keep one meaning.
let defaultKeys: Set<String> = [
    "os", "os_version", "browser", "browser_version", "platform",
    "screen_height", "screen_width", "initial_referrer",
    "utm_source", "utm_medium", "utm_campaign",
    "user_id", "distinct_id", "sdk_edition", "sdk_version", "timezone", "search_engine",
]

/// Never set once or removed as super properties (web `reservedProps`).
let reservedKeys: Set<String> = ["properties", "token", "timestamp"]

/// JSON-safe copy without empty keys and the keys in `drop`.
func cleanProperties(_ properties: [String: Any]?, drop: Set<String> = []) -> [String: Any] {
    guard let properties = properties else { return [:] }
    var out: [String: Any] = [:]
    for (key, value) in properties where !key.isEmpty && !drop.contains(key) {
        out[key] = jsonSafe(value)
    }
    return out
}

/// A value that will encode: anything else would fail the whole batch.
func jsonSafe(_ value: Any) -> Any {
    switch value {
    case is NSNull, is String:
        return value
    case let number as NSNumber:
        return JSONSerialization.isValidJSONObject([number]) ? number : number.stringValue
    case let dict as [String: Any]:
        return dict.mapValues(jsonSafe)
    case let list as [Any]:
        return list.map(jsonSafe)
    case let date as Date:
        // Same form as the web SDK's JSON.stringify(new Date())
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    default:
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .optional {
            return mirror.children.first.map { jsonSafe($0.value) } ?? NSNull()
        }
        return String(describing: value)
    }
}

func nowMillis() -> Int64 {
    Int64(Date().timeIntervalSince1970 * 1000)
}
