import Combine
#if os(macOS)
import AppKit
#endif
import Darwin
import notify
import Foundation
import Observation
import SwiftUI
import Synchronization
import Testing
@testable import Storage

/// An object with a key-value observable property.
private final class Counter: NSObject {
    @objc dynamic var count: Int = 0
}

/// The store for the cached test.
private let cachedStore: Mutex<Int> = Mutex(0)

/// A store that changes without telling anyone, for the stale cache test.
private let silentStore: Mutex<Int> = Mutex(0)

/// The store for the concurrent `withLock` test.
private let lockedStore: Mutex<Int> = Mutex(0)

/// The stores for the tests of refreshes that bring values.
private let publishedStore: Mutex<Int> = Mutex(0)
private let streamedStore: Mutex<Int> = Mutex(0)
private let linesStore: Mutex<Int> = Mutex(0)

/// A wrapper with nothing stored, for refreshing alone.
private func emptyState() -> Refreshable<Int> {
    Refreshable(get: { 0 }, set: { _ in })
}

/// Waits until the state's readers are told of a change that `trigger` causes.
private func change(of state: Refreshable<Int>, after trigger: () -> Void) async {
    await withCheckedContinuation { (told: CheckedContinuation<Void, Never>) in
        withObservationTracking({ _ = state.wrappedValue }, onChange: { told.resume() })
        trigger()
    }
}

@Suite(.timeLimit(.minutes(1))) struct RefreshableTests {

    @Test func setTellsReadersOfEveryCopy() async {
        let state: Refreshable<Int> = emptyState()
        let copy: Refreshable<Int> = state
        await change(of: copy) { state.wrappedValue = 1 }
    }

    @Test func settingAnEqualValueSavesButDoesNotTellReaders() async {
        let state: Refreshable<Int> = emptyState()
        await confirmation(expectedCount: 0) { changed in
            withObservationTracking({ _ = state.wrappedValue }, onChange: { changed() })
            state.wrappedValue = 0
        }
    }

    @Test func cachedValueFollowsSetsAndRefreshes() {
        // Debug builds call `get` on every cached read to check the cache, so this checks what a cached wrapper
        // returns, and the stale cache test checks that it caches.
        var state: Refreshable<Int> = Refreshable(get: { cachedStore.withLock { $0 } },
                                                               set: { value in cachedStore.withLock { $0 = value } })
        let subject: PassthroughSubject<Void, Never> = PassthroughSubject()
        state.refresh(on: subject)
        #expect(state.wrappedValue == 0)
        state.wrappedValue = 7
        #expect(state.wrappedValue == 7)
        cachedStore.withLock { $0 = 9 }
        subject.send()
        #expect(state.wrappedValue == 9)
    }

    @Test func withLockKeepsConcurrentChanges() async {
        let state: Refreshable<Int> = Refreshable(get: { lockedStore.withLock { $0 } },
                                                              set: { value in lockedStore.withLock { $0 = value } })
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<100 { group.addTask { state.withLock { $0 += 1 } } }
        }
        #expect(state.wrappedValue == 100)
        #expect(lockedStore.withLock { $0 } == 100)
    }

    @Test func staleCacheStopsDebugBuilds() async {
        await #expect(processExitsWith: .failure) {
            let state: Refreshable<Int> = Refreshable(get: { silentStore.withLock { $0 } }, set: { _ in })
            _ = state.wrappedValue
            silentStore.withLock { $0 = 1 }
            _ = state.wrappedValue
        }
    }

    @Test func refreshOnPublisher() async {
        var state: Refreshable<Int> = emptyState()
        let subject: PassthroughSubject<Void, Never> = PassthroughSubject()
        state.refresh(on: subject)
        await change(of: state) { subject.send() }
    }

    @Test func refreshWithAnimationReachesReadersOnTheMainActor() async {
        var state: Refreshable<Int> = Refreshable(get: { 0 }, set: { _ in }, animation: .default)
        let subject: PassthroughSubject<Void, Never> = PassthroughSubject()
        state.refresh(on: subject)
        await change(of: state) { subject.send() }
    }

    @Test func refreshOnAsyncSequence() async {
        var state: Refreshable<Int> = emptyState()
        let (stream, continuation): (AsyncStream<Void>, AsyncStream<Void>.Continuation) = AsyncStream.makeStream()
        state.refresh(on: stream)
        await change(of: state) { continuation.yield() }
    }

    @Test func refreshOnThrowingAsyncSequence() async {
        var state: Refreshable<Int> = emptyState()
        let (stream, continuation): (AsyncThrowingStream<Void, any Error>, AsyncThrowingStream<Void, any Error>.Continuation) =
            AsyncThrowingStream.makeStream()
        state.refresh(on: stream)
        await change(of: state) { continuation.yield() }
        continuation.finish(throwing: URLError(.networkConnectionLost))
    }

    @Test func refreshFromPublisherSavesAndTells() async {
        var state: Refreshable<Int> = Refreshable(get: { publishedStore.withLock { $0 } },
                                                              set: { value in publishedStore.withLock { $0 = value } })
        let subject: PassthroughSubject<Int, any Error> = PassthroughSubject()
        state.refresh(from: subject)
        await change(of: state) { subject.send(5) }
        #expect(state.wrappedValue == 5)
        #expect(publishedStore.withLock { $0 } == 5)
    }

    @Test func refreshFromAsyncSequenceSavesAndTells() async {
        var state: Refreshable<Int> = Refreshable(get: { streamedStore.withLock { $0 } },
                                                              set: { value in streamedStore.withLock { $0 = value } })
        let (stream, continuation): (AsyncStream<Int>, AsyncStream<Int>.Continuation) = AsyncStream.makeStream()
        state.refresh(from: stream)
        await change(of: state) { continuation.yield(7) }
        #expect(state.wrappedValue == 7)
        #expect(streamedStore.withLock { $0 } == 7)
    }

    @Test func refreshFromLinesAtURL() async throws {
        let file: URL = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).txt")
        try Data("not a number\n42\n".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var state: Refreshable<Int> = Refreshable(get: { linesStore.withLock { $0 } },
                                                              set: { value in linesStore.withLock { $0 = value } })
        await change(of: state) { state.refresh(fromLinesAt: file, decode: { Int($0) }) }
        #expect(state.wrappedValue == 42)
    }

    @Test func refreshOnNotification() async {
        var state: Refreshable<Int> = emptyState()
        let name: Notification.Name = Notification.Name(UUID().uuidString)
        state.refresh(on: name)
        await change(of: state) { NotificationCenter.default.post(name: name, object: nil) }
    }

    @Test func refreshOnAppDidBecomeActive() async {
        var state: Refreshable<Int> = emptyState()
        state.refresh(on: .appDidBecomeActive)
        await change(of: state) { NotificationCenter.default.post(name: .appDidBecomeActive, object: nil) }
    }

    @Test func refreshOnDarwinNotification() async {
        var state: Refreshable<Int> = emptyState()
        let name: String = "StorageTests.\(UUID().uuidString)"
        state.refresh(onDarwinNotification: name)
        await change(of: state) { notify_post(name) }
    }

    @Test func refreshOnKeyPath() async {
        var state: Refreshable<Int> = emptyState()
        let counter: Counter = Counter()
        state.refresh(on: \.count, of: counter)
        await change(of: state) { counter.count += 1 }
    }

    @Test func refreshOnFolder() async throws {
        let folder: URL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var state: Refreshable<Int> = emptyState()
        state.refresh(onFolderAt: folder)
        await change(of: state) { try? Data("hello".utf8).write(to: folder.appending(path: "file.txt"), options: .atomic) }
    }

    @Test func refreshEvery() async {
        var state: Refreshable<Int> = emptyState()
        state.refresh(every: .milliseconds(10))
        await change(of: state) {}
    }
}

#if os(macOS)
/// The package's cross-platform names for the app's lifecycle.
@MainActor struct AppLifecycleNameTests {

    @Test func appLifecycleNamesAreThePlatformsOwn() {
        #expect(Notification.Name.appDidBecomeActive == NSApplication.didBecomeActiveNotification)
        #expect(Notification.Name.appWillResignActive == NSApplication.willResignActiveNotification)
    }
}
#endif
