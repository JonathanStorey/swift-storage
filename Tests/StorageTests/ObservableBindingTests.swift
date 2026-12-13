import Combine
import Darwin
import notify
import Foundation
import Observation
import Testing
@testable import Storage

/// An object with a key-value observable property.
private final class Counter: NSObject {
    @objc dynamic var count: Int = 0
}

/// A wrapper with nothing stored, for watching alone.
private func emptyState() -> ObservableBinding<Int> {
    ObservableBinding(get: { 0 }, set: { _ in })
}

/// Waits until the state's readers are told of a change that `trigger` causes.
private func change(of state: ObservableBinding<Int>, after trigger: () -> Void) async {
    await withCheckedContinuation { (told: CheckedContinuation<Void, Never>) in
        withObservationTracking({ _ = state.wrappedValue }, onChange: { told.resume() })
        trigger()
    }
}

@Suite(.timeLimit(.minutes(1))) struct ObservableBindingTests {

    @Test func setTellsReadersOfEveryCopy() async {
        let state: ObservableBinding<Int> = emptyState()
        let copy: ObservableBinding<Int> = state
        await change(of: copy) { state.wrappedValue = 1 }
    }

    @Test func watchPublisher() async {
        var state: ObservableBinding<Int> = emptyState()
        let subject: PassthroughSubject<Void, Never> = PassthroughSubject()
        state.watch(subject)
        await change(of: state) { subject.send() }
    }

    @Test func watchAsyncSequence() async {
        var state: ObservableBinding<Int> = emptyState()
        let (stream, continuation): (AsyncStream<Void>, AsyncStream<Void>.Continuation) = AsyncStream.makeStream()
        state.watch(stream)
        await change(of: state) { continuation.yield() }
    }

    @Test func watchNotification() async {
        var state: ObservableBinding<Int> = emptyState()
        let name: Notification.Name = Notification.Name(UUID().uuidString)
        state.watch(notification: name)
        await change(of: state) { NotificationCenter.default.post(name: name, object: nil) }
    }

    @Test func watchDarwinNotification() async {
        var state: ObservableBinding<Int> = emptyState()
        let name: String = "StorageTests.\(UUID().uuidString)"
        state.watch(darwinNotification: name)
        await change(of: state) { notify_post(name) }
    }

    @Test func watchKeyPath() async {
        var state: ObservableBinding<Int> = emptyState()
        let counter: Counter = Counter()
        state.watch(\.count, of: counter)
        await change(of: state) { counter.count += 1 }
    }

    @Test func watchFolder() async throws {
        let folder: URL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var state: ObservableBinding<Int> = emptyState()
        state.watch(folderAt: folder)
        await change(of: state) { try? Data("hello".utf8).write(to: folder.appending(path: "file.txt"), options: .atomic) }
    }

    @Test func watchEvery() async {
        var state: ObservableBinding<Int> = emptyState()
        state.watch(every: .milliseconds(10))
        await change(of: state) {}
    }
}
