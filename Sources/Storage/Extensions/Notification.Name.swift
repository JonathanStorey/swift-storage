public import Foundation

public extension Notification.Name {

    /// Posted when the app becomes active, on every platform, under the name its platform gives it, such as
    /// `UIApplication.didBecomeActiveNotification`. For refreshing a value that may have changed while the app was away,
    /// as in `refresh(on: .appDidBecomeActive)`.
    static let appDidBecomeActive: Notification.Name = {
        // Spelled out, since the platforms' own constants belong to their main-actor application types.
        #if os(macOS)
        Notification.Name("NSApplicationDidBecomeActiveNotification")
        #elseif os(watchOS)
        Notification.Name("WKApplicationDidBecomeActiveNotification")
        #else
        Notification.Name("UIApplicationDidBecomeActiveNotification")
        #endif
    }()

    /// Posted when the app is about to stop being active, on every platform, under the name its platform gives it, such
    /// as `UIApplication.willResignActiveNotification`.
    static let appWillResignActive: Notification.Name = {
        #if os(macOS)
        Notification.Name("NSApplicationWillResignActiveNotification")
        #elseif os(watchOS)
        Notification.Name("WKApplicationWillResignActiveNotification")
        #else
        Notification.Name("UIApplicationWillResignActiveNotification")
        #endif
    }()
}
