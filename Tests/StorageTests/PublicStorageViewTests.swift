import Storage
import SwiftUI
import Testing

/// The README's view, compiled, so each property's type picks its shape and `$` as documented.
private struct Like: Codable, Equatable {
    var emoji: String
    var score: Int
}

private struct PostLikes: View {
    @PublicStorage("post-123") private var others: [Like]
    @PublicStorage("post-123") private var mine: Like?
    @PublicStorage("post-123", sort: \.score, order: .reverse, limit: 50) private var top: [Like]
    @PublicStorage private var defaultCollection: [Like]
    @PublicStorage private var defaultMine: Like?

    var body: some View {
        List {
            Text("\(others.count + (mine == nil ? 0 : 1)) likes")
            Button("Like") { $mine.wrappedValue = Like(emoji: "👍", score: 1) }
            if case .error(let error) = $others { Text(error.localizedDescription) }
            if case .syncing = _mine.status { ProgressView() }
            Text("\(top.count) \(defaultCollection.count)")
        }
        .refreshable { await _others.refresh() }
    }
}

struct PublicStorageViewTests {
    @Test @MainActor func aViewNeedsNoArgumentsForItsProperties() {
        _ = PostLikes()
        // What an app calls at launch, named here only, since calling it would reach CloudKit.
        _ = PublicStorage<Like?>.sendPending
    }
}
