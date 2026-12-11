import Foundation
import Observation

/// One Anki import, start to finish: upload → server converts → choose where each deck goes → write into the library.
@MainActor
@Observable
final class AnkiImportController {
    enum Phase: Equatable {
        case idle
        case uploading(filename: String, sent: Int64, total: Int64)
        case converting(filename: String, line: String)
        /// The converted decks are here; waiting for the owner's choices.
        case choosing
        case importing(AnkiImportProgress)
        case done(AnkiImportSummary)
        case failed(String)
    }

    /// What the owner chose for one deck.
    struct Choice: Equatable {
        var destination: AnkiDestination
        /// Name typed for a new course.
        var newName: String
    }

    private(set) var phase: Phase = .idle
    private(set) var result: AnkiImportResult?
    private(set) var filename = ""
    var choices: [String: Choice] = [:]
    /// Checked when the screen opens: nil = not checked yet.
    private(set) var serverCheck: ServerCheck = .unknown

    enum ServerCheck: Equatable {
        case unknown, checking
        case notConfigured
        case ready(version: String, claudeSignedIn: Bool)
        case failed(String)
    }

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var importID: String?
    @ObservationIgnored private var client: VPSClient?

    var isBusy: Bool {
        switch phase {
        case .uploading, .converting, .importing: return true
        default: return false
        }
    }

    // MARK: Server state

    func checkServer(connection: VPSConnection = .shared) async {
        guard connection.isConfigured else { serverCheck = .notConfigured; return }
        serverCheck = .checking
        do {
            let client = try connection.makeClient()
            let status = try await client.status()
            serverCheck = .ready(version: status.version, claudeSignedIn: status.claude?.available ?? false)
        } catch {
            serverCheck = .failed(VPSError.from(error).userMessage)
        }
    }

    // MARK: Steps

    /// Copies the picked file out of its security scope, then uploads and waits for the conversion.
    func start(picked url: URL, connection: VPSConnection = .shared) {
        guard !isBusy else { return }
        let name = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        guard ext == "apkg" || ext == "colpkg" else {
            phase = .failed("“\(name)” isn't an Anki package. Pick a .apkg or .colpkg file (in Anki: File › Export).")
            return
        }
        filename = name
        result = nil
        choices = [:]
        phase = .uploading(filename: name, sent: 0, total: 0)
        task = Task { [weak self] in
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("anki-import-\(UUID().uuidString).\(ext)")
            defer { try? FileManager.default.removeItem(at: temp) }
            // Copy out of the picker's security scope off the main actor using NSFileCoordinator
            // so iCloud Drive files that aren't materialized yet download cleanly.
            let copied: Result<Int64, Error> = await Task.detached {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                var coordError: NSError?
                var innerResult: Result<Int64, Error>?
                NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordError) { readableURL in
                    innerResult = Result {
                        try FileManager.default.copyItem(at: readableURL, to: temp)
                        return Int64((try temp.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0)
                    }
                }
                if let coordError { return .failure(coordError) }
                return innerResult ?? .failure(CocoaError(.fileReadUnknown))
            }.value
            switch copied {
            case .failure(let error):
                self?.phase = .failed("Couldn't read “\(name)”: \(error.localizedDescription)")
            case .success(let size):
                self?.phase = .uploading(filename: name, sent: 0, total: size)
                await self?.upload(temp, as: name, totalBytes: size, connection: connection)
            }
        }
    }

    private func upload(_ file: URL, as name: String, totalBytes: Int64, connection: VPSConnection) async {
        do {
            let client = try connection.makeClient()
            self.client = client
            let uploadBox = ProgressBox { [weak self] p in
                let sent = Int64((p.fraction ?? 0) * Double(totalBytes))
                Task { @MainActor in
                    if case .uploading = self?.phase {
                        self?.phase = .uploading(filename: name, sent: sent, total: totalBytes)
                    }
                }
            }
            var status = try await client.startImport(package: file, filename: name) { sent, total in
                let denom = max(total, totalBytes, 1)
                let frac = min(1, max(0, Double(sent) / Double(denom)))
                uploadBox.report(AnkiImportProgress(stage: "Uploading", fraction: frac))
            }
            importID = status.id
            var transientFailures = 0
            while !status.status.isFinished {
                phase = .converting(filename: name, line: status.status == .queued ? "Waiting in the server's queue…" : "Converting on the server…")
                try await Task.sleep(nanoseconds: 1_000_000_000)
                do {
                    status = try await client.importStatus(id: status.id)
                    transientFailures = 0
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    let vps = VPSError.from(error)
                    if vps.isTransient && transientFailures < 5 {
                        transientFailures += 1
                    } else {
                        throw error
                    }
                }
            }
            guard status.status == .succeeded else {
                phase = .failed(status.error?.message ?? "The server couldn't convert “\(name)”.")
                return
            }
            phase = .converting(filename: name, line: "Downloading the converted cards…")
            let data = try await client.importResult(id: status.id)
            // Decoding a big deck takes a while: off the main actor.
            let decoded = try await Task.detached(priority: .userInitiated) { try AnkiImportResult.decode(data) }.value
            result = decoded
            phase = .choosing
        } catch is CancellationError {
            phase = .idle
        } catch {
            phase = .failed(Self.message(error))
        }
    }

    /// Sets the default choice for every deck (called once the result is in, by the view).
    func prepareChoices(courses: [Course], preferredCourseID: UUID? = nil) {
        guard let result else { return }
        let deckCount = result.decks.count
        for deck in result.decks where choices[deck.id] == nil {
            let suggestion = AnkiDeckMapping.suggest(
                deck: deck,
                courses: courses,
                preferredCourseID: preferredCourseID,
                deckCount: deckCount
            )
            var newName = deck.shortName
            if case .new(let n) = suggestion { newName = n }
            choices[deck.id] = Choice(destination: suggestion, newName: newName)
        }
    }

    /// Creates any new courses, writes the cards, history and images, then reloads the card store.
    func runImport(library: LibraryStore, cards: CardStore) {
        guard case .choosing = phase, let result, let store = library.fileStore else { return }
        phase = .importing(AnkiImportProgress(stage: "Preparing", fraction: 0))
        let choices = self.choices
        let client = self.client
        let importID = self.importID
        task = Task { [weak self] in
            do {
                var targets: [String: AnkiCourseTarget] = [:]
                var created: [String: Course] = [:]
                for deck in result.decks {
                    guard let choice = choices[deck.id] else { continue }
                    switch choice.destination {
                    case .skip: continue
                    case .existing(let id):
                        if let course = library.manifest.course(id) { targets[deck.id] = AnkiCourseTarget(courseID: id, folder: course.folder) }
                    case .new(let typed):
                        let name = (choice.newName.isEmpty ? typed : choice.newName).trimmingCharacters(in: .whitespacesAndNewlines)
                        let finalName = name.isEmpty ? deck.shortName : name
                        // Two decks given the same new name share one course.
                        let course: Course
                        if let c = created[finalName.lowercased()] {
                            course = c
                        } else if let c = library.manifest.courses.first(where: { !$0.archived && $0.name.lowercased() == finalName.lowercased() }) {
                            course = c
                        } else {
                            course = await library.addCourse(name: finalName, term: library.currentTerm)
                        }
                        created[finalName.lowercased()] = course
                        targets[deck.id] = AnkiCourseTarget(courseID: course.id, folder: course.folder)
                    }
                }
                let finalTargets = targets
                guard let client else { throw VPSError.notConfigured }
                let io = FileStoreImportIO(store: store)
                let installID = InstallIdentity.id
                let box = ProgressBox { [weak self] p in Task { @MainActor in self?.progress(p) } }
                let summary = try await Task.detached(priority: .userInitiated) {
                    try await AnkiImporter.apply(result, targets: finalTargets, installID: installID, io: io,
                                                 fetchMedia: { name in try await client.importMedia(id: importID ?? "", name: name) },
                                                 progress: { box.report($0) })
                }.value
                await cards.load(from: library)
                // The converted copy is on this device now; the server can forget it.
                if let importID { try? await client.deleteImport(id: importID) }
                self?.phase = .done(summary)
            } catch is CancellationError {
                self?.phase = .failed("The import was stopped. Nothing is lost: run it again and it continues where it left off.")
            } catch {
                self?.phase = .failed(Self.message(error))
            }
        }
    }

    private func progress(_ p: AnkiImportProgress) {
        if case .importing = phase { phase = .importing(p) }
    }

    func fail(_ message: String) { phase = .failed(message) }

    func cancel() {
        task?.cancel()
        if case .uploading = phase { phase = .idle }
        if case .converting = phase { phase = .idle }
    }

    func reset() {
        task?.cancel()
        phase = .idle
        result = nil
        choices = [:]
        importID = nil
    }

    private static func message(_ error: Error) -> String {
        if let vps = error as? VPSError { return vps.userMessage }
        if let url = error as? URLError { return VPSError.from(url).userMessage }
        return error.localizedDescription
    }
}

/// Lets the importer (off the main actor) report progress to the main actor.
private final class ProgressBox: @unchecked Sendable {
    private let handler: @Sendable (AnkiImportProgress) -> Void
    private let lock = NSLock()
    private var last = Date.distantPast
    init(_ handler: @escaping @Sendable (AnkiImportProgress) -> Void) { self.handler = handler }

    /// At most ~10 updates a second, so a huge deck doesn't flood the UI.
    func report(_ p: AnkiImportProgress) {
        lock.lock()
        let now = Date()
        let due = now.timeIntervalSince(last) > 0.1 || p.fraction == 1
        if due { last = now }
        lock.unlock()
        if due { handler(p) }
    }
}
