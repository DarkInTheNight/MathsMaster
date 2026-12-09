import SwiftUI

/// Builds the confirmation (wording, what else goes with the item) and the action for every kind of item the
/// user can delete. The views only say `.longPressDelete(actions.request(for: item))`.
/// Files move to Settings › Recently Deleted; cards become tombstones; review logs are never touched.
///
/// One instance lives in the environment (`@Environment(DeleteActions.self) private var actions`).
@MainActor
@Observable
final class DeleteActions {
    @ObservationIgnored private let library: LibraryStore
    @ObservationIgnored private let cards: CardStore
    @ObservationIgnored private let inbox: InboxStore
    /// The last failure (a course that couldn't be moved, …); shown by `RootView` and logged.
    var failure: String?

    init(library: LibraryStore, cards: CardStore, inbox: InboxStore) {
        self.library = library
        self.cards = cards
        self.inbox = inbox
    }

    private func report(_ message: String) {
        AppLog.shared.error(message)
        failure = message
    }

    // MARK: Courses and documents

    func request(for course: Course) -> DeleteRequest {
        let cardCount = cards.cards(in: course.id).count
        let contents = library.contents(of: course, cards: cardCount)
        return DeleteRequest(name: course.name, message: DeleteCopy.course(contents: contents)) { [self] in
            if let failure = await library.deleteCourse(course, cards: cardCount) {
                report(failure)
            } else {
                await cards.load(from: library)
            }
        }
    }

    func request(for document: DocumentSummary) -> DeleteRequest {
        DeleteRequest(name: document.title, message: DeleteCopy.document(kind: document.kind)) { [self] in
            if let failure = await library.deleteDocument(document) { report(failure) }
        }
    }

    // MARK: Cards and decks

    func request(for card: Card) -> DeleteRequest {
        let preview = CardText.plainPreview(card.front)
        return DeleteRequest(name: preview.isEmpty ? "this card" : String(preview.prefix(60)), message: DeleteCopy.card) { [self] in
            await cards.delete(card)
        }
    }

    /// The deck of a course: its cards, not the course.
    func request(deckOf course: Course) -> DeleteRequest {
        let count = cards.cards(in: course.id).count
        return DeleteRequest(name: "\(course.name) deck", message: DeleteCopy.deck(cards: count), confirmLabel: "Delete deck") { [self] in
            await cards.deleteAll(in: course.id)
        }
    }

    // MARK: Inbox

    func request(for job: InboxJobFile) -> DeleteRequest {
        DeleteRequest(name: job.title, message: DeleteCopy.inboxJob) { [self] in await inbox.deleteJob(job) }
    }

    /// A card Claude proposed: deleting it rejects it.
    func request(forProposal entry: InboxLogic.Entry, in job: InboxJobFile) -> DeleteRequest {
        let front = CardPlainText.snippet(entry.card.front)
        return DeleteRequest(name: front.isEmpty ? "this card" : String(front.prefix(60)), message: DeleteCopy.inboxProposal) { [self] in
            await inbox.reject(entry.card, in: job)
        }
    }

    func request(for item: PendingJob) -> DeleteRequest {
        DeleteRequest(name: item.title, message: DeleteCopy.inboxPending) { [self] in await inbox.deletePending(item) }
    }
}
