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
- `FileStore` (actor): `readData`, `writeData`, `readJSON`, `writeJSON`, `append` (logs), `listDirectory` (handles iCloud placeholders), `importFile`, `moveToTrash` (loose files), `trashEntry` / `restoreEntry` / `purgeEntry` (Recently Deleted), `pdfPageSizes`, `url(_:)` (relative path → URL).
- On-disk layout: `LibraryLayout` and DESIGN.md §7.2.
  - Lecture notes: `Courses/<course>/Lecture notes/<name>.pdf` + `<name>.pdf.ink/document.json` + `pages/<pageID>.drawing`
  - Example sheets: `Example sheets/<name>.pdf` (questions) + `<name>.sheet/document.json` (answer pages, `ExampleSheetInfo`) + `pages/`
  - Notebooks: `Notebooks/<name>.mmnote/document.json` + `pages/`
  - Cards: `Courses/<course>/cards.json` (`DeckFile`); review logs: `Reviews/<installID>/<yyyy-MM>.jsonl` (`ReviewEntry` lines)

### Deleting (one mechanism everywhere; Core/Storage/LibraryTrash, Core/Logic/DeleteLogic, UI/Components/LongPressDelete + DeleteActions, UI/Settings/RecentlyDeletedView)

- **How a view offers Delete:** `.longPressDelete(actions.request(for: item))` with `@Environment(DeleteActions.self) var actions`. The modifier adds a destructive **Delete** to the item's long-press menu (put the item's other actions in the `extra:` closure: a view has one context menu), then shows an alert (“Delete “X”? …what else goes with it… You can restore it from Settings › Recently Deleted”) and only then runs the action. Swipe actions call the same confirmation through `trigger:`. Never use a bare `.contextMenu` / `.onDelete` / `role: .destructive` button that deletes without it. `DeleteActions` has one `request(…)` per item kind: course, document (lecture PDF / example sheet / notebook), card, a course's deck, Inbox batch, proposed card (= reject), pending Inbox job; notebook pages build theirs in `PagesSheet`.
- **Files are moved, never erased:** `LibraryStore.deleteCourse/deleteDocument` and `InboxStore.deleteJob` move the files into `.trash/<id>/items/<n>/…` with a `record.json` (`TrashRecord`: title, what went with it, date, original relative paths, and for a course its `Course` entry). `LibraryTrash` (Core, plain `FileManager` with an injected coordinated move) does `trash` (all-or-nothing: a failed move is rolled back), `list`, `restore` (back to the old path, or one shared numbered name if that is taken: `Notes 2.pdf` + `Notes 2.pdf.ink`), `purge`. Deleting a course takes its whole folder (documents, `cards.json`, card media) and its manifest entry; its Inbox batches are hidden while it is gone (`InboxStore.visibleJobs`). Reviews/ logs are never edited, so a restored course resumes its schedule; a restored document needs its course (otherwise: “Restore the course first”). Files in `.trash` are not backed up (BackupRules skips dot-folders; the server keeps what it already has). Nothing is purged automatically: only Settings › Recently Deleted › Empty or Delete Permanently erases.
- **Cards** are tombstones (`Card.deletedAt`, `CardTrash`): out of review (`ReviewQueue.isStudyable`) and the browser, listed in Recently Deleted for 60 days (`DeckMerge.tombstoneLifetime`), restore wins a deck merge. Deleting a deck deletes its cards, not the course.
- **Catalogue:** the optional Part IA “Introduction to Mechanics” is not offered; a library that already has it keeps it and can delete it like any course.

### Example sheets (Core/Sheets, Features/Editor)

- **Detection (Core/Sheets):** `SheetPDFReader` (PDFKit, `#if canImport(PDFKit)`: the one Core file that isn't Foundation-only, so detection can be tested on a generated PDF) turns a PDF into `SheetPageText` lines (top-left origin, points). `SheetQuestionDetector.detect` (pure) returns a `SheetLayout`: per-page content bands and `QuestionStart`s; `SheetLayout.regions(for:)` derives each question's `QuestionRegion`s (one per page). Stored in `ExampleSheetInfo.layout`, with a cache in `SheetQuestion.regions`. Hand edits: `DocumentManifest.insertQuestionStart / moveQuestionStart / removeQuestionStart` (renumber or retag pages, statuses, both runs). Detection runs when a sheet is indexed (`LibraryStore.makeManifest`) and again, if there is no layout, when the editor opens it.
- **Two page runs (`SheetRuns`):** on disk, `document.json › pages` = the per-question pages (tagged `question`, grouped in question order) and `sheet.printPages` = the Print run; ink for all of them is `pages/<id>.drawing`. In `EditorModel`, `manifest.pages` is only the run on the canvas (Print run, or the current question's pages); `runs` has the rest; `commitShownRun()` writes the canvas run back, `manifestForDisk()` composes what is saved. Never save `manifest` directly for a sheet. `sheet.format == nil` shows `AnswerFormatChooser` over a placeholder page.
- **Growth and export:** `AutoPagePolicy.grows` (notebooks and sheets) appends a page after real writing on the last page of the canvas run (tagged with the question in the per-question format). `SheetExportPlanner` decides export content (print run minus trailing blank pages; per-question: question order, trailing blank pages per question removed, optional blank page for unanswered); `EditorExport.renderSheetPDF` renders it, `PDFExporter.addBookmarks` writes the PDF outline.
- **UI:** `QuestionStrip` + `QuestionImageArea` (EditorPanels), `QuestionImageRenderer` (crops the PDF page with `PageRenderer.drawPDFPage`, trims white), `QuestionEditorSheet`, `SheetFormatChooser`, `ExportSheet` (format-aware). Print guides: `PrintGuides` (Core) drawn by `PageSurroundView` in `InkCanvasController` (wider `pageGap` for Print).
- **CI screenshots:** `MM_SMOKE_SCREEN=sheetchoose | sheet | sheetprint` seeds a generated sample sheet (`Services/SmokeSheet.swift`).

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
- **Anki import** (Cards › Import from Anki; `Features/Anki/`, logic in `Core/Anki/`): `AnkiImportController` drives pick (`fileImporter`, copied out of the security scope) → `startImport` → poll → `importResult` → `AnkiImportResult.decode` (off the main actor, tolerant: bad cards/reviews are counted, not fatal) → per-deck choice (`AnkiDeckMapping.suggest`: existing course, new course, skip) → `AnkiImporter.apply` (progress callback, cancellable) → `CardStore.load` → `deleteImport`. Card ids are the server's UUIDv5s, so re-imports add only what's new; cards deleted in the app stay deleted; existing cards are never overwritten. Review lines go to `Reviews/anki-import/<install8>-<yyyy-MM>.jsonl` (one writer per install, ids de-duplicated across all of them); FSRS replays them with the deck's imported `scheduler` (stored in `cards.json`). Media is stored in `Courses/<course>/cards-media/` (same name + different bytes → `<hash8>-name`, references rewritten). Cards Anki had scheduled but with no revlog start as new (reported in the summary). `AnkiImportIO` abstracts file access (FileStore in the app, a temp folder in tests); `MockVPSServer` serves `sampleImportResult` for tests.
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

### Per-card chat and *Check my attempt* (Core/Threads, Services/CardThread*, Features/Threads)

- **Open a thread:** `fullScreenCover(item:)` with `CardThreadView(request: ThreadRequest(cardID:, prefill:))`. Used by the review screen (*Explain* prefills `ThreadPrompts.explain`, *Discuss*, and *Discuss this* under a marking) and the card browser (swipe / long-press). Any other screen can do the same.
- **Files** (all inside the course folder, so they sync and are backed up like everything else):
  - `threads/<cardID>.<install>.jsonl`: each install appends **only to its own file**, so two app copies never write the same file; reading merges every `threads/<cardID>*.jsonl` (also plain `<cardID>.jsonl` and iCloud conflict copies) by record id (`ThreadLog.merge`). A line is `{"kind": "message" | "decision" | "run", …}`; unknown kinds are ignored, a half-synced last line is skipped. Messages are never rewritten; what you did with a proposal is a separate `decision` line.
  - `attempts/<cardID>/`: Pencil questions (`q-….png`), review attempts (`attempt-<stamp>.png`) and Claude's marking (`attempt-<stamp>.json`).
- **Talking to the server:** `CardThreadSession` (@MainActor, @Observable) sends `POST /v1/threads/{cardID}` with `courseId`, `cardId`, the card as it is now (`{id, front, back}`), the message and any Pencil image; it reads `ThreadReply` events (Core, pure), records the run id, and stores the finished message. A dropped connection or restart re-attaches with `threadEvents` (falling back to `GET /v1/threads/{id}`); `thread_busy` attaches to the active run. Handwriting can be sent as an image or read into text first (`transcribe` job, mode `text`).
- **Proposals are re-checked by the app** (`ProposalPolicy`, `TextDiff` in Core): the server's `additionsOnly` is ignored; the app diffs the proposal against the card *as it is now*. Additions-only edits show a badge and **Apply**; anything that removes or rewrites existing text, or breaks the card format (`CardText.lint`), shows the diff with removals struck through and needs an explicit confirmation, never a silent apply. Applying keeps the card id and review history and appends a `CardRevision` (`by: .claude`); **Undo** restores it.
- **Check my attempt:** `AttemptChecker` renders the review ink with `AttemptImage` (black on white, cropped), submits a `check_attempt` job with the card text and the image (`VPSJobRequest.checkAttempt(courseId:card:attempt:)`), polls it and shows `AttemptMarkingPanel` above the answer.
- **States:** `AIAvailability` (Core) maps `GET /v1/status` and `VPSError`s to *not connected*, *not reachable*, *token rejected*, *Claude not signed in*, *usage limit*, *back up first*; the thread screen shows a banner with the fix, keeps the draft, and shows *busy / failed / Try again* on the conversation.
- **Tests:** `Tests/MathsMasterCoreTests/ThreadTests.swift` (diff, proposals, files, streaming and jobs against `MockVPSServer`). CI screenshot: `MM_SMOKE_SCREEN=thread` opens a seeded thread against an in-memory mock server (`ThreadSmokeHook`).
