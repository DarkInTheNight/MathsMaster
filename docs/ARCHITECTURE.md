# MathsMaster: code architecture and seams

The design is in [`DESIGN.md`](DESIGN.md). This file says where the code lives and how the workstreams plug together.

## Layout

```
MathsMaster2.swiftpm/            the Swift Playgrounds app project (open this folder in Playgrounds)
  Package.swift                 owned by the repo; never edit it through Playgrounds' settings UI
  App/                          @main app, RootView (first run / loading / error / main)
  Core/                         Foundation-only models and pure logic; also built by the root Package.swift for `swift test`
    Models/                     LibraryManifest, Course, DocumentManifest, Page, Card, ReviewEntry, CalendarDate …
    Storage/                    LibraryLayout (folder and file names), JSONCoding (sorted keys, ISO dates, JSON lines)
    Logic/                      CambridgeCalendar (term weeks), Part IB course list, manifest edits
  Services/                     FileStore (actor, coordinated I/O), LibraryLocation (bookmark), LibraryStore (@Observable), AppLog
  UI/                           shell (split view, sidebar, routes), Today, course pages, settings, theme
  Features/
    Editor/                     WORKSTREAM B: notes and PDF editor
    Review/, Cards/             WORKSTREAM C: flashcards, review, Today's review block
Package.swift                   CI-only: builds Core as a library so unit tests run
Tests/MathsMasterCoreTests/     Swift Testing unit tests for Core
.github/workflows/ci.yml        Xcode 26.x build (Release, generic iOS, unsigned) + IPA artifact; `swift test`;
                                compile with every Xcode 26.x (ci/compile-matrix.sh); launch smoke test (ci/launch-smoke.sh)
```

## Rules

- **Swift 6 toolchain, Swift 5 language mode** (`swiftLanguageModes: [.v5]`), so UIKit/PencilKit/PDFKit delegate code doesn't fight strict concurrency while everything is compiled only on CI. UI types are `@MainActor`; `FileStore` is an actor.
- **Core imports Foundation only.** Anything that needs UIKit, PDFKit or SwiftUI goes in `Services/`, `UI/` or `Features/`. New Core logic should get a test in `Tests/MathsMasterCoreTests`.
- **CI uses Xcode 26.x (iOS 26 SDK)**, the SDK in Swift Playground 4.7. Don't use iOS 27 APIs.
- **CI launches the app.** `launch-smoke` builds Debug (as Playgrounds does), runs it in an iPad simulator with no library and then with a fixture library (`MM_SMOKE_LIBRARY`, CI only), and fails on a crash; screenshots and any crash report are in the `launch-smoke` artifact. `compile-matrix` compiles the app with every Xcode 26.x compiler (Swift 6.2.0 → newest), because Swift Playground ships an older compiler than the newest Xcode.
- **Never copy a project over an existing one in the iCloud Playgrounds folder.** iCloud keeps both and makes `App(1)`, `Core(1)` … duplicates, which Playgrounds compiles as duplicate types. Get builds onto the iPad with Working Copy (pull) instead.
- **Every text field is a `TextEntryField`** (`UI/Components/TextEntryField.swift`), never a bare `TextField`/`TextEditor`, `.searchable` or a text field in an `.alert` (use `NameEntrySheet`). Apps run from Swift Playgrounds 4.7 on current iPadOS get a caret but no on-screen keyboard (a Playgrounds bug, also in system pickers); `TextEntryField` falls back to an in-app keyboard made of SwiftUI buttons. Settings › Typing; logic and tests in `Core/Logic/TextEntry.swift`. The smoke test types a notebook title with it (`MM_SMOKE_SCREEN=typing`).
- **All library I/O goes through `FileStore`** (coordinated, atomic). Never write with `Data.write` directly into the library folder.
- **Files are the truth.** Models are `Codable` with a `schemaVersion`; JSON is written with sorted keys and ISO-8601 dates (no fractional seconds).
- **No third-party packages** without a reason in the PR; never ones with macros, plugins or binary targets.
- Pushing a change to `.github/workflows/` needs the gh token (see project notes): `env -u GH_TOKEN -u GITHUB_TOKEN git -c credential.helper= -c credential.helper='!gh auth git-credential' push`.

## Seams

### App shell → features

- `AppRoute` (UI/Shell/AppRoute.swift) holds the full-screen destinations. Pushing one hides the sidebar.
  - `.document(DocumentSummary)` → `DocumentEditorView(document:)` (B)
  - `.review(ReviewScope)` → `ReviewSessionView(scope:)` (C)
  - `.cardBrowser(courseID:)` → `CardBrowserView(courseID:)` (C)
- Push from anywhere with `NavigationLink(value: AppRoute…)`, or `@Environment(\.openRoute) var openRoute; openRoute(.review(.all))`.
- Placeholder views that the workstreams replace (same names, same initialisers):
  - B: `DocumentEditorView`, `ReadOnlyPDFView` (Features/Editor)
  - C: `ReviewSessionView`, `ReviewHeroCard` (Today), `CourseDeckSummaryView` (course page), `CardsHomeView` (sidebar → Cards), `CardBrowserView` (Features/Review, Features/Cards)

### Data

- `LibraryStore` (@Observable, @MainActor, in the environment as `@Environment(LibraryStore.self)`):
  - `manifest` (courses, terms), `documentsByCourse`, `documents(in:kind:)`, `document(_:)`, `rescan(_:)`
  - `loadManifest(for:)` / `saveManifest(_:for:)`: a document's page list (`DocumentManifest`)
  - `importPDFs(_:into:kind:)`, `createNotebook(in:title:template:)`
  - `deckURL(course)`, `reviewLogURL(for:)`, `fileStore`, `noteOpened(_:pageIndex:)`, `recents`, `upcomingSheets`
- `FileStore` (actor): `readData`, `writeData`, `readJSON`, `writeJSON`, `append` (logs), `listDirectory` (handles iCloud placeholders), `importFile`, `moveToTrash`, `pdfPageSizes`, `url(_:)` (relative path → URL).
- On-disk layout: `LibraryLayout` and DESIGN.md §7.2.
  - Lecture notes: `Courses/<course>/Lecture notes/<name>.pdf` + `<name>.pdf.ink/document.json` + `pages/<pageID>.drawing`
  - Example sheets: `Example sheets/<name>.pdf` (questions) + `<name>.sheet/document.json` (answer pages, `ExampleSheetInfo`) + `pages/`
  - Notebooks: `Notebooks/<name>.mmnote/document.json` + `pages/`
  - Cards: `Courses/<course>/cards.json` (`DeckFile`); review logs: `Reviews/<installID>/<yyyy-MM>.jsonl` (`ReviewEntry` lines)

### Workstream D (VPS)

Talks to the app only through files and the HTTP API in DESIGN.md §5.5 and §7.7. Card JSON must decode as `Card` / `DeckFile` (Core/Models/Card.swift).

### VPS client (Core/VPS, Services/VPSConnection, Services/BackupController)

Everything that talks to the server (`server/API.md`, `server/openapi.json`) goes through one typed client. Next tasks (Inbox/generation UI, per-card chat, Anki import UI) call it; they don't build URLRequests.

- **Get a client:** `try VPSConnection.shared.makeClient()` (main actor) returns a `VPSClient` for the saved address and Keychain token, or throws `VPSError.notConfigured`. `VPSConnection.shared.isConfigured` says whether to show server features at all. Settings › Server (`UI/Settings/ServerSettingsView.swift`) edits it.
- **`VPSClient`** (Core/VPS/VPSClient.swift; `Sendable`, never on the main actor; just `await` it):
  - Jobs: `submitJob(.generateCards(courseId:lectures:instructions:))` / `.checkAttempt(courseId:cardId:attempt:)` / `.transcribe(…)`, or a raw `VPSJobRequest(kind:courseId:params:attachments:)` (e.g. `explain`, `enhance_cards`); then `waitForJob(job, onUpdate:)` (polls every 3 s, `job.statusLine` is the progress text), `job(id:)`, `jobs(…)`, `cancelJob(id:)`. Read the result with `job.decodeResult(VPSGenerateCardsResult.self)` (cards are `JSONValue`; decode each as `Card`) or `VPSExplainResult` / `VPSCheckAttemptResult`. Store a generate result as `Inbox/jobs/<jobID>.json`.
  - Per-card chat: `for try await event in client.sendThreadMessage(threadId: card.id, VPSThreadMessage(courseId:cardId:message:intent:card:attachments:))` yields `.run`, `.status`, `.delta` (append to the bubble), `.done(entry)` (replace the bubble with `entry.text`; `entry.proposals` are `JSONValue`s to show as Apply / Keep talking), `.error`. Cancelling the task only stops listening; the run continues server-side: `threadEvents(threadId:runId:after:)` re-attaches, `thread(id:)` reads the finished messages. Append both messages to `threads/<cardID>.jsonl` yourself. Attachments: `VPSAttachment.png(data)` (Pencil writing, lassoed regions, attempts).
  - Anki import: `startImport(package: fileURL)` (streams from disk) → poll `importStatus(id:)` until `.succeeded` (summary + decks for the Inbox line) → `importResult(id:)` (raw JSON `Data`; decode off the main actor) → `importMedia(id:name:)` per media file into `cards-media/` → `deleteImport(id:)`.
  - Backup: `manifest()`, `putFile`, `getFile`, `deleteFile` (used by `BackupEngine`).
- **Errors:** every call throws `VPSError` (`.offline`, `.timeout`, `.unauthorized`, `.server(status:code:message:)`, …). Show `error.userMessage`; switch on `error.code` (`guidelines_missing`, `thread_busy`, `claude_auth`, …). `.isTransient` = worth retrying later. Claude features need the library and `AI/card-guidelines.md` in the mirror: the server answers `409` otherwise and `userMessage` says "back up first"; `VPSStatus.claudeReady` tells you up front (get it with `client.status()`).
- **Backup** (`BackupEngine` actor + `BackupController.shared`): `backUpNow(library:)`, automatic every 15 min while the app is open (`BackupAutoRunner` in `MathsMasterApp`). It uploads what the server doesn't have (SHA-256 compare, hashes cached by size + mtime), streams files from disk, never deletes on the server, and skips `Logs/`, `Exports/` and dot-files (`BackupRules`). Call `BackupController.shared.backUpNow(library:)` before a Claude request if the mirror may be stale.
- **Tests and previews:** `MockVPSServer` (Core/VPS/MockVPSServer.swift) is an in-memory server with the API's shapes and errors; `MockVPSTransport(server:)` plugs it into `VPSClient(configuration:transport:)`. `VPSConnection.shared.transportFactory` swaps it app-wide. Tests also run it behind a `URLProtocol` to cover `URLSessionTransport`. `VPSContractTests` checks every endpoint the client uses against `server/openapi.json` and decodes the `API.md` examples; `LiveServerContractTests` runs a round trip against a real server when `MM_CONTRACT_URL` and `MM_CONTRACT_TOKEN` are set.
- **Never** log or print the token, put it in the library folder or UserDefaults, or hard-code a server address.

### AI card generation and the Inbox (Core/Inbox, Services/InboxStore, UI/Inbox)

"Make cards with Claude" (course page toolbar, or a document tile's context menu) sends a `generate_cards` job (`InboxLogic.request`): `courseId` is the course's UUID string (what `library.json` holds), `params` are the chosen `lectures` / `documents` (paths relative to the course folder) / `instructions`. Claude gets the whole course from the mirror; `InboxStore.submit` runs a backup first, checks `status()` (`AIReadiness`: not connected, offline, token refused, Claude signed out, library/guidelines not backed up) and only then submits.

- **Files (all plain, conflict-free across the two app copies):**
  - `Inbox/jobs/<jobID>.json`: the finished job (`InboxJobFile`: proposed cards + Claude's report). Written once, never edited.
  - `Inbox/triage/<installID>.jsonl`: accept / reject decisions (`TriageDecision`), append-only, one file per install. A decision from any install counts. Rejected cards keep a fingerprint of their front, so a later job proposing the same card again is hidden ("N hidden, rejected before"), per course.
  - `Inbox/pending/<installID>.json`: jobs this install submitted and is still waiting for (or that failed). On launch `InboxStore.load` re-reads it and resumes polling (`resumePolling`), so closing the app mid-job loses nothing; the result is written to `Inbox/jobs/` when the job finishes.
- **Accepting** adds a `Card` to the course's `cards.json` with the proposal's id (two installs accepting the same card merge into one), `origin = .claude(job)`, and `source` resolved to an `Anchor` (document + page) when the notes are in the library. There are no review entries, so FSRS derives state "new". *Edit* opens the existing `CardEditorView` (live MathJax preview) and saves into the deck; *Open source* jumps to the page (sets the document's last position, then pushes `.document`).
- **Seams:** `InboxStore` is created in `MathsMasterApp` and loaded in `MainSplitView`; `CardStore.saveMany` writes a deck once for many cards. Other AI features (chat, enhance, Anki import) can reuse `AIReadiness`, `AIReadinessBanner` and `PendingJobRow`.
- **CI screenshot:** `MM_SMOKE_SCREEN=inbox` (CI only) seeds a sample job into the fixture library.
