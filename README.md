[Full Documentation](https://docs.openreplay.com/en/ios-sdk/)

Setting up tracker

## Installation

Releases are git tags; use the latest one.

### Swift Package Manager (recommended)

In Xcode, File → Add Package Dependencies, then enter `https://github.com/openreplay/ios-tracker.git`. Or in `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/openreplay/ios-tracker.git", from: "1.0.28"),
]
```

Add the `OpenReplay` product to your target, then `import OpenReplay`.

### CocoaPods

New versions are no longer published to CocoaPods trunk; the last one there is 1.0.26, which has no product analytics. For a newer version, install the pod from its git tag:

```ruby
pod 'Openreplay', :git => 'https://github.com/openreplay/ios-tracker.git', :tag => '1.0.28'
```

With CocoaPods the module is `Openreplay`, so use `import Openreplay` instead of `import OpenReplay` in the examples below.

## Usage

```swift
// AppDelegate.swift
import OpenReplay

//...

class AppDelegate: UIResponder, UIApplicationDelegate {

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {

        Openreplay.shared.serverURL = "https://your.instance.com/ingest"
        Openreplay.shared.start(projectKey: "projectkey", options: .defaults)

        // ...
        return true
    }
```

Options (default all `true`)

```swift
let crashes: Bool
let analytics: Bool
let performances: Bool
let logs: Bool
let screen: Bool
let wifiOnly: Bool
```

### Internal CA / SSL pinning

Behind a private CA (e.g. AD Certificate Services), the SDK's own requests fail
with `-1202` unless the app gets to evaluate server trust for them too. Hand it
either the delegate that already does that for your own traffic, or a whole
session:

```swift
let options = OROptions.defaults
options.urlSessionDelegate = mySSLDelegate   // forwards auth challenges
// or hand over the session entirely (wins over urlSessionDelegate):
options.urlSession = myCustomSession

Openreplay.shared.start(projectKey: "projectkey", options: options)
```

The delegate is retained, so pass an object that outlives the recording. It may
implement `urlSession(_:didReceive:completionHandler:)`, the task-level
`urlSession(_:task:didReceive:completionHandler:)`, or both. With neither set,
the system default TLS evaluation runs as before.

Setting up touches listener

```swift
// SceneDelegate.Swift
import OpenReplay

// ...
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        let contentView = ContentView()
            .environmentObject(TodoStore())

        if let windowScene = scene as? UIWindowScene {
            let window = TouchTrackingWindow(windowScene: windowScene) // <<<< here
            window.rootViewController = UIHostingController(rootView: contentView)
            self.window = window
            window.makeKeyAndVisible()
        }
    }
```

Adding sensitive views (will be blurred in replay)

```swift
import OpenReplay

// swiftUI
Text("Very important sensitive text")
    .sensitive()

// UIKit
Openreplay.shared.addIgnoredView(view)
```

Adding tracked inputs

```swift

// swiftUI
TextField("Input", text: $text)
    .observeInput(text: $text, label: "tracker input #1", masked: Bool)

// UIKit will use placeholder as label and sender.isSecureTextEntry to mask the input
Analytics.shared.addObservedInput(inputEl)
```

Observing views

```swift
// swiftUI
TextField("Test")
  .observeView(title: "Screen title", viewName: "test input name")

// UIKit
Analytics.shared.addObservedView(view: inputEl, title: "Screen title", viewName: "test input name")
```

will send IOSScreenEnter and IOSScreenLeave when view appears/dissapears on/from screen

### Product analytics

`Openreplay.shared.analytics` has the same API as the web tracker's
`tracker.analytics`: custom events with super properties, and user profiles.
They are sent to `/v1/sdk/i` under the current session's token. Calls made
before the session starts are queued until it is running.

```swift
let analytics = Openreplay.shared.analytics

analytics.identify("user-42") // also sets the session's user ID
analytics.people.set(["email": "ada@example.com", "plan": "pro"])
analytics.people.setOnce(["signup_source": "ad"])
analytics.people.increment("logins")

// Added to every event and kept across app launches.
analytics.events.register(["app_flavor": "beta"])
analytics.track("purchase", properties: ["sku": "x1", "price": 9.5])

analytics.reset() // on logout
```

`reset()` ends the running session, because the backend attributes events to
the session's user: what was recorded until then goes out with it, and the
rest of the run is recorded as a new, anonymous session with a new device id.
Called while the app is in the background, the new session starts when the
app returns to the foreground.
Profiles are deleted from the dashboard; the SDK cannot delete them.

`email`, `name`, `first_name`, `last_name`, `phone` and `avatar` fill the
profile's fields; other keys become custom properties. Profile changes need an
identified user, so call `identify()` or `setUserID()` first. `setUserID()`
replaces `/` with `_`, as the web tracker does, so the session and the profile
share one id. `event()` stays a replay event; use `track()` for product
analytics.
