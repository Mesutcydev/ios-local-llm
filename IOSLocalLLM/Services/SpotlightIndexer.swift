import Foundation
import CoreSpotlight
import UniformTypeIdentifiers

// MARK: - SpotlightIndexer
//
// Indexes local conversations into CoreSpotlight so the user can find a past
// chat straight from the iOS home-screen search and tap to deep-link back into
// it. Index lives on-device; nothing is uploaded. Tap handling is wired in
// IOSLocalLLMApp via `onContinueUserActivity(CSSearchableItemActionType)`.

enum SpotlightIndexer {

    static let domain = "com.codelens.conversation"

    private static let queue = DispatchQueue(label: "com.codelens.spotlight-indexer", qos: .utility)
    private static let generationLock = NSLock()
    nonisolated(unsafe) private static var generation: UInt64 = 0

    private static func currentGeneration() -> UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        return generation
    }

    @discardableResult
    private static func advanceGeneration() -> UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        generation &+= 1
        return generation
    }

    /// Invalidates any pending async reindex/index work immediately.
    /// Called by `ConversationStore.clearAllForWipe()` before deletion runs.
    static func cancelPendingForWipe() {
        _ = advanceGeneration()
    }

    /// Cancels all pending indexing work, waits for any in-flight serialized
    /// CoreSpotlight operation to finish, and deletes all searchable items.
    static func cancelAndDeleteAll() async throws {
        _ = advanceGeneration()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { continuation.resume() }
        }
        try await CSSearchableIndex.default().deleteAllSearchableItems()
    }

    /// Rebuild the whole index from the current conversation list. Serialized
    /// and generation-checked so a pre-wipe callback can never re-index wiped
    /// conversations after `cancelAndDeleteAll()`.
    static func reindexAll(_ conversations: [StoredConversation]) {
        let gen = advanceGeneration()
        let items = conversations.map(searchableItem(for:))
        queue.async {
            guard currentGeneration() == gen else { return }
            let index = CSSearchableIndex.default()
            let deleteSem = DispatchSemaphore(value: 0)
            index.deleteSearchableItems(withDomainIdentifiers: [domain]) { _ in
                deleteSem.signal()
            }
            _ = deleteSem.wait(timeout: .now() + 5)

            guard currentGeneration() == gen, !items.isEmpty else { return }
            let indexSem = DispatchSemaphore(value: 0)
            index.indexSearchableItems(items) { _ in
                indexSem.signal()
            }
            _ = indexSem.wait(timeout: .now() + 5)
        }
    }

    /// Upsert a single conversation (called after each save).
    static func index(_ conversation: StoredConversation) {
        let gen = currentGeneration()
        let item = searchableItem(for: conversation)
        queue.async {
            guard currentGeneration() == gen else { return }
            let sem = DispatchSemaphore(value: 0)
            CSSearchableIndex.default().indexSearchableItems([item]) { _ in
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 5)
        }
    }

    static func remove(id: UUID) {
        let identifier = id.uuidString
        queue.async {
            let sem = DispatchSemaphore(value: 0)
            CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: [identifier]) { _ in
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 5)
        }
    }

    private static func searchableItem(for c: StoredConversation) -> CSSearchableItem {
        let attr = CSSearchableItemAttributeSet(contentType: .text)
        attr.title = c.title
        let firstUser = c.messages.first(where: { $0.role == "user" })?.content ?? ""
        attr.contentDescription = String(firstUser.prefix(200))
        attr.keywords = ["chat", "ioslocalllm", "ai", "conversation", "assistant"]
        attr.contentModificationDate = c.updatedAt
        return CSSearchableItem(
            uniqueIdentifier: c.id.uuidString,
            domainIdentifier: domain,
            attributeSet: attr
        )
    }
}
