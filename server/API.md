# MathsMaster VPS API (v1)

This is the contract the iPad and iPhone apps code against. The machine-readable version is [`openapi.json`](openapi.json), generated from the code; a test keeps both in step. Design background: `docs/DESIGN.md` §4.8 (Anki import), §5 (Claude), §7.7 (VPS).

- **Base URL:** whatever the owner sets up, e.g. `https://mathsmaster.example.ts.net` (Tailscale) or `https://mm.example.com` (Caddy). Every path starts with `/v1`.
- **Auth:** `Authorization: Bearer mm_…`, one token per app install (see [Auth](#auth)). Only `GET /v1/health` is open; `GET /v1/calendar/supervisions.ics` uses a secret `?token=…` query parameter.
- **Format:** JSON in UTF-8, except file bodies (raw bytes) and thread replies (server-sent events). Times are ISO 8601 UTC (`2026-11-22T09:14:03.120Z`).
- **Errors** always look like `{"error": {"code": "guidelines_missing", "message": "…"}}` with a fitting HTTP status. Codes are listed in [Errors](#errors). The app should show the message and switch on the code.

## Contents

1. [Auth](#auth)
2. [Meta](#meta)
3. [Backup mirror](#backup-mirror)
4. [Anki import](#anki-import)
5. [Example sheets](#example-sheets)
6. [AI study helpers](#ai-study-helpers)
7. [AI coaching & blind practice](#ai-coaching--blind-practice)
8. [Documents & PDF outlines](#documents--pdf-outlines)
9. [Voice transcription](#voice-transcription)
10. [Schedule & Google Calendar feed](#schedule--google-calendar-feed)
11. [Claude jobs](#claude-jobs)
12. [Claude threads](#claude-threads)
13. [Errors](#errors)
14. [Limits](#limits)
15. [Not yet](#not-yet)

---

## Auth

Each app copy (iPad Playgrounds, iPad SideStore, iPhone) gets its own token, created on the VPS:

```
mathsmaster-server token add "iPad · Playgrounds"
```

The token is printed once; the server stores only its SHA-256. The app keeps it in its Keychain (never in the library folder, which is synced) and sends it on every request. `token revoke NAME` disables one device without touching the others. A missing, unknown or revoked token gets `401 unauthorized`.

The service listens on `127.0.0.1` and relies on the layer in front for transport security: Tailscale (WireGuard, with `tailscale serve` for HTTPS) or Caddy with a real certificate. See [README.md](README.md).

## Meta

### `GET /v1/health`
No auth. `{"ok": true}`. For uptime checks.

### `GET /v1/status`
What the Settings → VPS screen shows.

```json
{
  "version": "0.1.0",
  "device": {"id": "dev_…", "name": "iPad · Playgrounds"},
  "mirror": {"files": 1840, "bytes": 612000000, "lastUpload": "2026-11-22T09:14:03.120Z"},
  "library": true,
  "guidelines": true,
  "claude": {"runner": "agy", "available": true, "model": "gemini-4-neon-medium"},
  "jobs": {"queued": 1, "running": 1},
  "pdf": {"renderer": true},
  "sheets": {"aiDetect": true, "provider": "agy"},
  "aiStudy": true,
  "solutionsCache": true,
  "socraticHints": true,
  "coaching": true,
  "docOutline": true,
  "voiceTranscribe": true,
  "scheduleAI": true,
  "supervisionsFeed": true
}
```

`library` / `guidelines`: whether `library.json` and `AI/card-guidelines.md` are in the mirror yet. Card generation needs both. `pdf.renderer`: poppler-utils is installed, so scanned PDFs can be read (below). `sheets.aiDetect`: whether fast vision-based example-sheet question detection (`POST /v1/sheets/detect-questions`) is available and which provider serves it (`agy` or `claude`). `aiStudy`: whether fast AI study endpoints (`POST /v1/cards/gather-topic`, `POST /v1/sheets/theory-cards`) are available. `solutionsCache`: whether hidden per-sheet `solutions.json` caching (`POST /v1/sheets/prepare-solutions`, `GET /v1/sheets/solutions-status`) is enabled. `socraticHints`: whether deeply Socratic multi-method hints (`POST /v1/sheets/hint`) are available. `coaching`: whether AI coaching & blind targeted practice endpoints (`POST /v1/coaching/blind-practice`, `POST /v1/coaching/evaluate-practice`) are available. `docOutline`: whether fast `pypdf` lecture outline extraction (`POST /v1/docs/extract-outline`) is available. `voiceTranscribe`: whether maths-aware voice transcription (`POST /v1/audio/transcribe`) is available. `scheduleAI`: whether natural-language supervision scheduling (`POST /v1/schedule/apply-natural`) is available. `supervisionsFeed`: whether the Google Calendar supervision `.ics` feed endpoints (`/v1/calendar/supervisions*`) are enabled.

## Backup mirror

The VPS keeps a plain copy of the library folder, path for path. The app is the source of truth; the mirror never pushes changes back. Nightly snapshots of the mirror (restic) give history. The mirror is also what Claude reads, so keeping it current means Claude sees the latest notes without per-request uploads.

Paths are library-relative with `/` separators, e.g. `Courses/Linear Algebra/cards.json`. Send them percent-encoded in the URL (`Courses/Linear%20Algebra/cards.json`). The server normalises names to Unicode NFC and rejects `..`, `.`, empty segments, backslashes, control characters, absolute paths and junk names (`.DS_Store`).

### `GET /v1/manifest`

```json
{
  "files": [
    {"path": "Courses/Linear Algebra/cards.json", "size": 40213,
     "sha256": "9f2c…", "modified": "2026-11-22T09:00:00Z", "uploaded": "2026-11-22T09:14:03.120Z"}
  ],
  "fileCount": 1, "bytes": 40213, "lastUpload": "2026-11-22T09:14:03.120Z"
}
```

`modified` echoes the `X-Modified` header sent with the upload (null if none). Files placed in the mirror by other means (a restic restore) appear too, with `modified`/`uploaded` null.

### `PUT /v1/files/{path}`

Create or replace one file. Body: the raw bytes (`Content-Type: application/octet-stream`).

| Header | |
|---|---|
| `X-Content-SHA256` | optional, recommended: hex SHA-256 of the body. On mismatch → `400 hash_mismatch` and nothing is written. |
| `X-Modified` | optional: the file's modification time in the library (ISO 8601), stored for restores. |

Writes are atomic (temp file + fsync + rename). Response: the manifest entry for the file. A file can't sit where a folder exists or vice versa → `409 path_conflict`.

### `GET /v1/files/{path}`
The raw bytes, with `X-Content-SHA256`. Used by *Settings → Backups → Restore*, which always restores into a **new** folder: list the manifest, then download every file.

### `DELETE /v1/files/{path}`
Removes the file from the mirror. It goes to a server-side trash, purged after `MM_TRASH_DAYS` (30). `404` if absent.

### Recommended sync loop (app side)

1. Debounce changes (and run on launch/foreground, optionally Wi-Fi only).
2. `GET /v1/manifest`, hash local files (cache hashes by size + mtime), and compare.
3. `PUT` each local file whose hash differs or is missing on the server; `DELETE` server files the library no longer has.
4. Skip caches and per-install noise: `.open-<installID>` heartbeat files and anything in the app sandbox. Do upload `library.json`, `AI/card-guidelines.md`, `Courses/**` (including `cards.json`, `ai-instructions.md`, PDFs and `.drawing` ink), `Reviews/**`, `Inbox/jobs/**`, `.trash/` is optional.
5. Show "VPS backup: 2 min ago" from `lastUpload`.

## Anki import

One-off import of an Anki deck with its review history (DESIGN.md §4.8). iOS has no zip/zstd, so the VPS unpacks it.

Supported: `.apkg` and `.colpkg` in every format Anki writes: the current one (`collection.anki21b`, zstd, schema 18, zstd media), legacy 2 (`collection.anki21`) and legacy 1 (`collection.anki2`).

### `POST /v1/imports?filename=Methods.apkg`
Body: the raw package bytes. Returns `202` with the import status (below) and converts in the background. The uploaded package is deleted as soon as conversion ends.

### `GET /v1/imports/{import_id}`

```json
{
  "id": "imp_20261122T091403_ab12cd34",
  "status": "succeeded",
  "filename": "Methods.apkg", "size": 1203344,
  "createdAt": "…", "finishedAt": "…",
  "summary": {"decks": 1, "cards": 214, "notes": 214, "reviews": 1930, "media": 3, "suspended": 2, "cardsWithWarnings": 0},
  "decks": [{"id": "1795318240149", "name": "IB::Methods", "cardCount": 214, "reviewCount": 1930, "suggestedCourseId": "c-methods"}],
  "warnings": [],
  "error": null
}
```

`status`: `queued` → `running` → `succeeded` | `failed` (`error` = `{code, message}`). Poll every second or two; small decks finish in well under a second. Show the Inbox item as *"Methods: 214 cards, 1,930 past reviews"*.

`suggestedCourseId` matches the deck name against course names in the mirrored `library.json`; the user confirms the mapping.

### `GET /v1/imports/{import_id}/result`

The full conversion. Shape:

```jsonc
{
  "schemaVersion": 1,
  "kind": "anki-import",
  "id": "imp_…",
  "source": {"format": "anki21b", "schema": 18, "collectionCreated": "2025-09-01T04:00:00Z", "filename": "Methods.apkg"},
  "summary": { … as above … },
  "decks": [{
    "id": "1795318240149",                 // Anki deck id (string)
    "name": "IB::Methods",                 // full Anki name, "::" for nesting
    "cardCount": 214, "reviewCount": 1930, "suggestedCourseId": "c-methods",
    "scheduler": {
      "fsrsEnabled": true,                 // null if the package doesn't say
      "fsrsParams": [0.212, 1.2931, …],    // the deck preset's FSRS parameters, or null
      "fsrsVersion": 6,                    // 6, 5 or 4: which parameter set that is
      "desiredRetention": 0.9,
      "learnStepsMinutes": [1, 10], "relearnStepsMinutes": [10],
      "newPerDay": 20, "reviewsPerDay": 200, "leechThreshold": 8, "configName": "Default"
    }
  }],
  "cards": [{
    "id": "57a4c06b-625f-5089-bea8-408fd4116648",   // UUIDv5 of (note GUID, card ordinal): stable across re-imports
    "deck": "1795318240149",
    "front": "Statement and Proof of the Cayley\\(-\\)Hamilton Theorem",
    "back": "<b>Statement:</b> if \\(\\chi_A(t) = …\\) then \\[\\chi_A(A) = 0.\\] <img src=\"diagram.png\">",
    "tags": ["cayley-hamilton"],                    // lower-cased Anki tags ("::" kept)
    "label": "Theorem",                             // Definition | Theorem | Practice | Synthesis | Other, from the front
    "lecture": 14,                                  // from a tag like L14 / Lecture14 / LA::L14, else null
    "flagged": true, "suspended": false,
    "origin": {
      "kind": "anki", "noteId": 1795318240212, "noteGuid": "G};A01]J3_", "cardId": 1795318240212, "ord": 0,
      "notetype": "Basic", "template": "Card 1", "deckName": "IB::Methods",
      "fields": {"Front": "…$…$…", "Back": "…"},   // raw Anki fields, untouched (for export back to Anki)
      "tags": ["cayley-hamilton"], "flag": 1
    },
    "anki": {                                        // Anki's own state: a cross-check for the app's FSRS replay
      "type": "review", "queue": "review", "due": 11, "dueDate": "2026-12-02",
      "intervalDays": 40, "easeFactor": 2.3, "reps": 9, "lapses": 1, "left": 0,
      "fsrs": {"stability": 31.2, "difficulty": 5.1, "desiredRetention": 0.9, "decay": 0.154, "lastReview": "…"}  // if Anki had FSRS on
    },
    "warnings": [],                                  // e.g. "back: unpaired $ left as is"
    "createdAt": "…", "updatedAt": "…"
  }],
  "reviews": [{
    "id": "22ef1bdb-d3e6-5b89-b630-6552473f0159",   // UUIDv5 of (GUID, ord, revlog id): re-imports de-duplicate
    "card": "57a4c06b-…",
    "t": "2026-09-23T03:30:40.395Z",
    "rating": 3,          // 1 Again, 2 Hard, 3 Good, 4 Easy; 0 = not a review (manual reschedule / forget)
    "ms": 41000,          // answer time
    "session": null,
    "kind": "learn",      // learn | review | relearn | filtered | manual | reschedule
    "source": "anki",
    "anki": {"revlogId": 1790134240395, "intervalDays": null, "intervalSeconds": 600,
             "lastIntervalDays": 0, "lastIntervalSeconds": null, "factor": 0, "type": 0}
  }],
  "media": [{"name": "diagram.png", "size": 69, "sha256": "7c36…", "referencedBy": ["57a4c06b-…"]}],
  "warnings": []
}
```

What the app does with it (DESIGN.md §4.8):

- **Cards:** front and back are the Anki template output with `{{FrontSide}}<hr id=answer>` removed from the back, plus the one approved mechanical fix: `$…$` → `\( … \)`, `$$…$$` → `\[ … \]` (and Anki's `[$]…[/$]`, `[$$]…[/$$]`). `\$` stays literal; an unpaired `$` is left alone and reported in `warnings`. HTML entities and markup are untouched. Cloze cards render the active deletion as `<b>[…]</b>` (or `<b>[hint]</b>`) on the front and `<b>answer</b>` on the back. Write accepted cards into the course's `cards.json`, keeping `origin`.
- **Reviews:** append them to the review log (e.g. `Reviews/anki-import/<yyyy-mm>.jsonl`, one JSON object per line exactly as given). FSRS replays them to get each card's state. Lines with `rating` 0 aren't reviews: a `manual` line with `intervalDays` 0 is Anki's *Forget* (reset to new); other `manual`/`reschedule` lines only moved the due date. `filtered` lines are reviews done in a filtered deck. Use `scheduler.fsrsParams` for the deck if present (DESIGN.md §4.6).
- **Media:** download each file from `/media/{name}` into `Courses/<course>/cards-media/`, and resolve `<img src="name">` against that folder. (The card sanitiser needs to allow `<img src>` pointing into `cards-media/` for imported cards.)
- **Re-import:** ids are deterministic, so importing the same deck again updates the same cards and the review ids de-duplicate.

### `GET /v1/imports/{import_id}/media/{name}`
One media file (raw bytes).

### `DELETE /v1/imports/{import_id}`
Deletes the result and media from the server once the app has stored them. Unclaimed results are purged after `MM_TRASH_DAYS`.

The same conversion runs offline: `mathsmaster-server import-apkg deck.apkg -o out.json --media ./media`.

## Example sheets

### `POST /v1/notes/detect-lectures/start` / `GET /v1/notes/detect-lectures/{job_id}`

Async variant (no HTTP timeout risk). `start` takes the same multipart body (`file`, optional `course_name`; uses
`MM_MAX_UPLOAD_MB`, not the JSON cap) and returns `202` `{job_id: "dl_…", status: "queued", progress, pages_done, page_count}`.
Poll `GET`: `status` is `queued|running|done|error`, with live `progress` ("Scanning pages 1–8 of 72…"), `pages_done`,
`page_count`; `result` (same shape as the synchronous response) when done, `error` `{code, message}` on failure.
Jobs live in memory for 1 hour; per-job timeout 600 s; unknown id → 404.

### `POST /v1/notes/detect-lectures`

`multipart/form-data`: `file` (the notes PDF) and optional `course_name`. Typed pages go to the AI as a compact page index; scanned / handwritten pages are rendered into labelled contact sheets (`PAGE n` per tile, 8 pages per sheet, 3 sheets per AI call). Returns `{"lectures": [{"number", "title", "start_page", "end_page", "start_y", "end_y", "confidence"}], "page_count", "method": "text"|"vision"|"hybrid"}` with contiguous 1-indexed inclusive ranges covering `1..page_count`. `start_y` / `end_y` are normalized top-down page fractions (`0.0` top, `1.0` bottom; `start_y` in `[0, 0.95]`, `end_y` in `[0.05, 1]`): when Lecture k+1 starts partway down page Q (`y > 0.08`) Lecture k ends on that same page with `end_y = next.start_y` (vision: read off ruler ticks drawn on each tile, placed just above the heading; typed: PyMuPDF/poppler line boxes minus a 0.015 margin); a top-of-page start ends the previous lecture on page Q-1 at `end_y = 1.0`. Clients should default missing `start_y` to 0 and `end_y` to 1. Malformed AI output yields a single lecture spanning the whole PDF. Errors: `400 bad_pdf`, `413 too_large`, `503 ai_unavailable` / `pdf_tools_missing`. Needs poppler-utils (`pdftoppm`, `pdftotext`) and Pillow.

### `POST /v1/sheets/detect-questions`

Fast vision-based detection of numbered question bounding boxes on rendered example-sheet or handwritten/marked-script pages. Stages the page images in a temporary directory with subtle `100..900` (`0.1..0.9`) vertical margin ruler ticks, chunks >8-page documents into parallel 8-page vision batches on the fast AI lane (`agy` `gemini-4-hydrogen-low` with `--json-schema`, or Claude Sonnet `low` fallback), and returns PDF-point crop rectangles.

```json
{
  "filename": "V+M ES1.pdf",
  "mode": "printed_sheet",
  "expectedQuestions": [{"number": 1, "label": "1."}],
  "pages": [
    {"pageIndex": 0, "widthPt": 595, "heightPt": 842, "mediaType": "image/jpeg", "data": "<base64>"}
  ]
}
```

- `mode`: `"printed_sheet"` (default; tight question boxes) or `"handwritten_script"` (full-width `x=0..widthPt` margin-safe splitting for handwritten/marked scripts and Revision Supo Tripos attempts).
- `expectedQuestions`: optional parent example-sheet question list used as a disambiguation hint.
- Limits: at most 40 pages and 35 MB total decoded image bytes (`image/jpeg`, `image/png`, `image/webp`). Oversized raw-pixel scans (`min(widthPt, heightPt) > 900`) are normalized to A4 short-edge (`595.276 pt`).

Response:

```json
{
  "provider": "agy",
  "model": "gemini-4-hydrogen-low",
  "durationMs": 1234,
  "questions": [
    {
      "number": 1,
      "label": "1.",
      "regions": [{"page": 0, "x": 58.0, "y": 166.7, "width": 484.0, "height": 74.1}]
    }
  ]
}
```

### `POST /v1/sheets/detect-questions-pdf`

`multipart/form-data`: `file` (PDF up to 40 pages / 80 MB), optional `mode` (`"handwritten_script"` default, or `"printed_sheet"`), and optional `expected_questions_json` (JSON array of `{"number", "label"}`). Renders each page at 1200 px long-edge via `pdftoppm -jpeg` (natively preserving PDF `/Ink` and `/Stamp` `/Annots`), normalizes oversized raw-pixel Quartz page dimensions to A4 short-edge (`595.276 pt`), and delegates to the same 8-page parallel vision splitter as `POST /v1/sheets/detect-questions`. Errors: `400 bad_pdf` / `too_many_pages` / `bad_expected_questions`, `413 too_large`, `503 ai_unavailable` / `pdf_tools_missing`.

### `POST /v1/sheets/theory-cards`

Identifies the definitions, theorems, lemmas and mid-proof techniques needed for an example-sheet or past-paper question and matches them against the student's flashcards.

- **Cached fast path:** if a hidden `solutions/<sheetHash>.json` sidecar already exists for the sheet/question, its `keyTheorems` are matched on the fast lane (`agy` `gemini-4-hydrogen-low` + `--json-schema`, with automatic runtime fallback to `claude` in `auto` mode) in ~2 s (`usedCachedSolutions: true`).
- **Uncached solve-first path:** if not cached yet, runs on the reasoning/jobs lane (`agy` `gemini-4-neon-medium`, with `auto` fallback to `claude`) and instructs the model to internally work out a complete solution / proof outline in private reasoning first (without spoiling it in `summary`) so every non-obvious mid-proof lemma, theorem, and trick is caught (`usedCachedSolutions: false`).

```json
{
  "filename": "V+M ES1.pdf",
  "questionNumber": 3,
  "sheetHash": "optional-stable-hash",
  "courseId": "optional-course-id",
  "generateMissingCards": true,
  "questionText": "optional extracted question text",
  "pages": [
    {"pageIndex": 0, "mediaType": "image/jpeg", "data": "<base64>"}
  ],
  "cards": [
    {"id": "57a4c06b-…", "courseId": "c-vm", "front": "Rank-nullity theorem", "tags": ["linear-maps"]}
  ]
}
```

Limits: at least one page image, non-empty `questionText`, or cached solution entry; at most 8 pages (≤ 15 MB total decoded image bytes, `image/jpeg`, `image/png`, `image/webp`); up to 1,000 compact card summaries. When `generateMissingCards: true`, the response also includes `generatedCards` (up to 12 standalone spoiler-free Anki-HTML+MathJax gap flashcards for required definitions/theorems/techniques not yet covered by `cardIds`).

Response:

```json
{
  "provider": "agy",
  "model": "gemini-4-hydrogen-low",
  "durationMs": 1800,
  "cardIds": ["57a4c06b-…"],
  "summary": "Key theory needed: rank-nullity theorem and kernel/image dimensions.",
  "missingConcepts": ["Matrix representation of linear maps"],
  "usedCachedSolutions": true,
  "generatedCards": [
    {"front": "State the matrix representation of a linear map", "back": "...", "label": "Definition", "tags": ["linear-maps"], "concept": "Matrix representation"}
  ]
}
```

`cardIds` contains only valid IDs present in the request's `cards` list (deduplicated, ordered most relevant first).

### `POST /v1/sheets/question-chat/{thread_id}`

Starts a streaming Antigravity supervisor turn for an Example Sheet or untimed Past Paper / Tripos Bank question and returns `text/event-stream` SSE (`run`, `status`, `delta`, `done`, `error`).

- Uses the 4-Mode Supervisor Prompt: direct answers for general formulas/theorems/definitions/notation/local checks (Mode A), strict single-step `Step L + 1` hints when stuck (Mode B), brief transparent spoiler warning + choice for problem-specific tricks (Mode C), and immediate zero-pushback override respect (Mode D).
- Seamlessly binds to the mirrored course workspace (`require_guidelines=False`) or a standalone `_questions/<thread_id>/` workspace for unassigned Tripos papers, and upgrades cleanly if a course is matched later without `409 course_mismatch`.
- Extracts inline `<!-- mm:theory_cards [...] -->` (`theoryCards`), `<!-- mm:proposals [...] -->` (`proposals`), and `<!-- mm:weaknesses [...] -->` (`detectedWeaknesses`) onto the final `done` message.

### `GET /v1/sheets/question-chat/{thread_id}`

Returns the server's persisted copy of a per-question AI chat thread (`id`, `courseId`, `courseName`, `documentKind`, `documentTitle`, `filename`, `questionNumber`, `questionLabel`, `triposQuestionId`, `activeRunId`, `messages`).

### `GET /v1/sheets/question-chat/{thread_id}/runs/{run_id}/events`

Re-attaches to a question-chat run's SSE event stream from `after`+1 (for iPad sleep/disconnect recovery; finished runs are retained for 1 hour).

### `DELETE /v1/sheets/question-chat/{thread_id}`

Resets the server-side AI session for a question-chat thread so the next message starts fresh.

### `POST /v1/sheets/prepare-solutions`

Queues a background `prepare_solutions` job on the reasoning/jobs lane (`agy` `gemini-4-neon-medium`, with `auto` fallback to `claude`) to solve an example sheet or past paper **once** and store a hidden structured sidecar at `<data>/solutions/<sheetHash>.json` (never exposed in `/v1/manifest`). Returns `200` if already cached (unless `force: true`), or `202` with the queued/running job.

```json
{
  "filename": "V+M ES1.pdf",
  "sheetHash": "optional-stable-hash",
  "courseId": "optional-course-id",
  "documentPath": "Example sheets/V+M ES1.pdf",
  "questionText": "optional extracted sheet text",
  "pages": [
    {"pageIndex": 0, "mediaType": "image/jpeg", "data": "<base64>"}
  ],
  "force": false
}
```

### `GET /v1/sheets/solutions-status`

Checks whether hidden cached solutions exist (or are being prepared) for a sheet, keyed by `sheetHash` and/or `filename` (plus optional `courseId`, `questionNumber`). **Never exposes raw `solution` text unless `includeSolution=true` is explicitly passed.**

```json
{
  "ready": true,
  "status": "ready",
  "sheetHash": "a1b2c3d4e5f60718",
  "filename": "V+M ES1.pdf",
  "courseId": "c-vm",
  "provider": "agy",
  "model": "gemini-4-neon-medium",
  "generatedAt": "2026-12-11T11:30:00.000Z",
  "jobId": null,
  "questionCount": 8,
  "questions": [
    {
      "questionNumber": 1,
      "keyTheorems": ["Rank-nullity theorem"],
      "hintCount": 3,
      "isAIReference": true,
      "model": "gemini-4-neon-medium",
      "generatedAt": "2026-12-11T11:30:00.000Z"
    }
  ]
}
```

### `POST /v1/sheets/hint`

Returns a deeply Socratic, multi-method hint (`hintLevel`: `1`, `2`, or `3`) for an example-sheet or past-paper question. Always inspects the student's partial working (`attemptImage` and/or `studentMessage`) first and guides them along *their* method when valid or salvageable; any cached AI solution is treated strictly as a sanity-check reference, never a rigid script. Never spoils the full solution.

```json
{
  "filename": "V+M ES1.pdf",
  "questionNumber": 3,
  "hintLevel": 1,
  "questionPages": [
    {"pageIndex": 0, "mediaType": "image/jpeg", "data": "<base64>"}
  ],
  "attemptImage": "<optional base64 PNG/JPEG/WebP of handwritten partial working>",
  "questionText": "optional question text",
  "studentMessage": "optional note on what you have tried so far",
  "sheetHash": "optional-stable-hash",
  "courseId": "optional-course-id"
}
```

Response:

```json
{
  "provider": "agy",
  "model": "gemini-4-neon-low",
  "durationMs": 2100,
  "hint": "Look at the kernel of \\(T\\): what happens if you pick a basis for \\(\\ker T\\) first?",
  "hintLevel": 1,
  "referencedCachedSolution": true
}
```

## AI study helpers

### `POST /v1/cards/link-notes`

Links existing flashcards to the lecture/page/section they came from (read-only: never edits card text or review history). Body: `{"course_name": "Quantum Mechanics", "cards": [{"id", "front", "back"}], "pages": [{"page": 1, "lecture_number": 1, "lecture_title": "Lecture 1", "text": "..."}]}` (`page` is the 1-indexed page of the unified course PDF). Cards go to the AI in chunks of 40. Response: `{"links": [{"card_id", "lecture_number", "lecture_title", "source_page", "section", "confidence", "suggested_order"}], "provider", "model", "durationMs", "heuristicChunks"}` with one link per input card (unmatched cards: null fields, confidence 0), `source_page` snapped to a real page, `suggested_order` a global 1..N in lecture/page order. Chunks the AI garbles fall back to a low-confidence word-overlap match (`heuristicChunks`).

### Incremental lecture-range `generate_cards`

`POST /v1/jobs` `generate_cards` accepts optional `params`: `lecture_number`, `lecture_title`, `page_start`, `page_end` (1-indexed, inclusive, pages of the unified PDF; camelCase spellings also work) and `existing_card_fronts` (list of strings; truncated server-side). With `page_start` the server slices the PDFs to that range, the AI generates only for it (skipping existing fronts, chronological order), and each card comes back with `lectureNumber`, `lecture` and `source.page`/`sourcePage` shifted to full-PDF numbers.

### `POST /v1/cards/from-sheet`

Mine an example sheet for the few concepts worth knowing cold (equivalent characterisations, criteria, theorems/lemmas proven on the sheet, definitions, techniques). Proposals only; may return 0 cards. Request: `{course_name, sheet_name, questions: [{number, prompt_text, solution_text|null}], existing_card_fronts: [], sheet_pdf_base64?}` (null/empty `solution_text` is solved on the fly; `sheet_pdf_base64` is a fallback when no question text was extracted). Response: `{cards: [{front, back, tags, source_sheet, source_question, why_important}], summary, provider, model, durationMs}`. Cards are Anki HTML + MathJax; fronts already in `existing_card_fronts` are dropped.

### `POST /v1/cards/deck-chat`

Antigravity deck & Exam Mastery assistant (course or whole deck). Request: `{course_name|null, messages: [{role, content}], cards: [{id, front, back, lecture_number, tags, due_date, suspended, course_order, pool_tier?, starred?, flagged?, label?, source_page?, section?, cleared_current_pass?, spot_repeat_due?}], upcoming_events: [{title, date, kind}], today, mastery_context?, other_courses?}`; the last message must be from the user. Response: `{reply, proposed_new_cards: [{front, back, tags, lecture_number, kind?, source_page?, section?, source_document?, starred?, pool_tier?, course_order?, insert_after_card_id?, insert_before_card_id?, target_course_id?, target_course_name?}], proposed_edits: [{card_id, old_front, new_front, old_back, new_back, reason, kind?, set_tags?, add_tags?, remove_tags?, lecture_number?, clear_lecture?, source_page?, section?, source_document?, clear_source?, starred?, flagged?, pool_tier?, target_course_id?, target_course_name?}], proposed_reorder: {summary, moves: [{card_id, course_order, before_card_id?, after_card_id?, reason}]} | null, proposed_schedule: {summary, actions: [{card_id, action: set_due|repeat_before|pause|resume|full_course_only|main_pool|uninitialised|clear_pass|unclear_pass|clear_spot_repeat|star|unstar, due_date, target_date, target_reps, reason}]} | null, proposed_deletes?: [{card_id, reason}], proposed_deck_settings?: {summary, course_id?, apply_globally?, mark_initialised?, target_passes?, target_date?, current_pass?, reset_passes?}}`. Nothing is applied server-side; metadata-only edits are preserved, and unknown `card_id`s and malformed actions are dropped.

### Universal `proposed_cards`

`POST /v1/sheets/hint` and `POST /v1/coaching/evaluate-practice` responses carry `proposed_cards: [{front, back, tags, source_ref}]` (empty unless the student asked to add a flashcard).

### `POST /v1/cards/gather-topic`

Gathers flashcards relevant to a topic or exam concept from up to 1,000 compact card summaries, ordered from foundational definitions/theorems to applications, and lists important concepts not yet covered. Runs on the fast AI lane (`agy` `gemini-4-hydrogen-low` + `--json-schema`, with automatic runtime fallback to `claude` in `auto` mode).

```json
{
  "topic": "Markov chains hitting times",
  "courseName": "Markov Chains",
  "cards": [
    {"id": "uuid1", "courseId": "c-mc", "front": "Definition of hitting time and hitting probability", "tags": ["hitting-times"]},
    {"id": "uuid2", "courseId": "c-mc", "front": "Theorem: hitting probabilities are minimal non-negative solution", "tags": ["hitting-times"]}
  ]
}
```

Limits: non-empty `topic` (≤ 500 chars), up to 1,000 compact card summaries.

Response:

```json
{
  "provider": "agy",
  "model": "gemini-4-hydrogen-low",
  "durationMs": 1200,
  "cardIds": ["uuid1", "uuid2"],
  "summary": "Found 2 cards covering hitting time definitions and the minimal non-negative solution theorem.",
  "missingConcepts": ["Absorption probabilities", "Expected hitting times recurrence"]
}
```

## AI coaching & blind practice

### `POST /v1/coaching/blind-practice`

Generates a fresh, self-contained Cambridge Tripos-style practice question targeting 1–2 of the student's active weaknesses **without naming or hinting at the weakness in `questionMarkdown`**. Runs on the reasoning/jobs lane (`agy` `gemini-4-neon-medium` + `--json-schema`, with automatic `auto` fallback to `claude`).

```json
{
  "courseName": "Linear Algebra",
  "weaknesses": [
    {"id": "w-1", "category": "missing_hypothesis", "concept": "Rank-nullity", "summary": "Forgets to check finite-dimensionality", "count": 2}
  ],
  "recentQuestionSnippets": ["Prove that every linear map on a finite-dimensional space..."],
  "difficulty": "standard"
}
```

`difficulty`: `"standard"` (default) or `"tripos_rider"`.

Response:

```json
{
  "provider": "agy",
  "model": "gemini-4-neon-medium",
  "durationMs": 4200,
  "practiceId": "prac_20261211T120000_ab12cd34",
  "questionMarkdown": "Let \\(T: V \\to W\\) be an injective linear map with \\(\\dim V = \\dim W\\). Must \\(T\\) be surjective?",
  "targetWeaknessIds": ["w-1"],
  "hiddenTrapNote": "Tests whether the student checks finite-dimensionality before invoking rank-nullity.",
  "hints": [
    "Level 1: Does the problem assume \\(V\\) is finite-dimensional?",
    "Level 2: Try a shift map on an infinite-dimensional vector space.",
    "Level 3: Consider \\(p(x) \\mapsto x p(x)\\) on \\(\\mathbb{R}[x]\\)."
  ]
}
```

### `POST /v1/coaching/evaluate-practice`

Evaluates a student's blind practice attempt (`attemptImage` and/or `attemptText`) strictly obeying the **Socratic multi-method pedagogy rule** (respects any valid proof method; evaluates the student's working honestly on its own merits). Returns whether targeted weaknesses were conquered (`resolvedWeaknessIds`) and any newly observed weaknesses (`newWeaknesses`).

```json
{
  "courseName": "Linear Algebra",
  "questionMarkdown": "Let \\(T: V \\to W\\) be an injective linear map...",
  "targetWeaknessIds": ["w-1"],
  "hiddenTrapNote": "Tests whether the student checks finite-dimensionality.",
  "attemptImage": "<optional base64 PNG/JPEG/WebP>",
  "attemptText": "No: take T(p) = x p(x) on R[x]..."
}
```

Response:

```json
{
  "provider": "agy",
  "model": "gemini-4-neon-medium",
  "durationMs": 3900,
  "verdict": "correct",
  "feedbackMarkdown": "Clean and rigorous counterexample!",
  "resolvedWeaknessIds": ["w-1"],
  "newWeaknesses": []
}
```

`verdict`: `"correct"` | `"minor_issues"` | `"incorrect"`. `resolvedWeaknessIds` only ever contains IDs present in the request's `targetWeaknessIds` (and is always empty when `verdict` is `"incorrect"`).

## Documents & PDF outlines

### `POST /v1/docs/extract-outline`

Fast (<1 s), zero-AI lecture/chapter/section outline extractor powered by `pypdf`. Reads the PDF directly from the VPS mirror when `relativePath` (plus optional `courseId`) is backed up, or accepts optional `pages` / `outlineText`. Checks PDF bookmarks (`reader.outline`) first; if absent, scans page text for `Lecture N`, `Chapter N`, `Section N.M`, and `§N` headings.

```json
{
  "courseId": "c-la",
  "relativePath": "Lecture notes/LA notes.pdf"
}
```

Response (`page` and `level` are 0-based):

```json
{
  "entries": [
    {"title": "Lecture 1: Vector Spaces", "page": 0, "level": 0},
    {"title": "Section 1.1: Subspaces", "page": 2, "level": 1}
  ],
  "source": "bookmarks",
  "pageCount": 66
}
```

## Voice transcription

### `POST /v1/audio/transcribe`

Maths-aware voice transcription recognising Cambridge Mathematical Tripos course names (*Topological Spaces*, *Markov Chains*, *Variational Principles*, *supo*, etc.) and mathematical terminology.

- **Backend priority:**
  1. If `MM_GEMINI_API_KEY` is configured on the VPS, calls the Gemini REST API (`MM_GEMINI_TRANSCRIBE_MODEL`, default `gemini-2.5-flash`) with inline audio for ~1–2 s transcription (falling back to the fast runner on transient/quota errors).
  2. Otherwise (`$0-extra` default), stages the audio file in a temp dir and runs the fast `agy` lane (`gemini-4-hydrogen-low` reading the file via `read_file`).

```json
{
  "mediaType": "audio/m4a",
  "data": "<base64 audio, max 15 MB decoded>",
  "contextHint": "supervision schedule"
}
```

Supported `mediaType` values: `audio/m4a`, `audio/mp4`, `audio/wav`, `audio/webm`.

Response:

```json
{
  "provider": "agy",
  "model": "gemini-4-hydrogen-low",
  "durationMs": 1450,
  "text": "Move my Probability supo from Tuesday 2pm to Thursday 4pm"
}
```

## Full-text & "Ask AI to find it" search

A disposable SQLite FTS5 index (`<data>/cache/search-index.sqlite3`, never synced) covers every non-deleted card, the text of every lecture-notes / example-sheet / past-paper PDF page in the mirror (0-based `pageIndex`; re-parsed only when a PDF's mtime/size changes) and the Tripos bank (`Past papers/tripos-bank.json`). It is built lazily on first search and refreshed after uploads.

### `POST /v1/search/semantic`

```json
{"query": "that problem integrating around a keyhole contour with a branch cut", "courseId": null,
 "filter": "all", "includeLockedMocks": false, "limit": 12}
```

`filter` is `all | cards | notesAndSheets | pastPapers`. Pipeline: AI query expansion (fast lane, `agy` → `claude` fallback) → FTS5/BM25 recall of up to ~36 candidates → AI rerank with a one-sentence `whyItMatches` and `confidence`. Only candidate ids can be returned; if the AI is unavailable the top BM25 hits are returned. `mockLocked` questions and past-paper pages (years 2024+) are never returned unless `includeLockedMocks` is true.

Response: `{query, expandedTerms[], summary, hits[{id, kind: card|documentPage|pastPaperQuestion, courseId, courseName, documentId, documentKind, cardId, questionId, pageIndex, title, subtitle, snippet, whyItMatches, confidence}], indexedStats{cards, pdfPages, pastPaperQuestions}}`.

### `POST /v1/search/reindex`

Incrementally updates the index. Response: `{"ok": true, "cards": 412, "pdfPages": 1280, "pastPaperQuestions": 1820}`.

## Schedule & Google Calendar feed

### `POST /v1/schedule/apply-natural`

Fast-lane (`agy` `gemini-4-hydrogen-low` + `--json-schema`, `auto` fallback to `claude`) parser that turns a natural-language supervision instruction (additions, reschedules, swaps, cancellations) into structured operations.

```json
{
  "instruction": "move my Probability supo from Tuesday 2pm to Thursday 4pm and add Fluid Dynamics supo Monday 11am",
  "nowISO": "2026-12-11T10:00:00Z",
  "timezone": "Europe/London",
  "courses": [
    {"id": "c-prob", "name": "Probability"},
    {"id": "c-fd", "name": "Fluid Dynamics"}
  ],
  "existingSupervisions": [
    {
      "id": "supo-1",
      "title": "Probability Supervision",
      "courseId": "c-prob",
      "start": "2026-12-15T14:00:00Z",
      "end": "2026-12-15T15:00:00Z",
      "location": "CMS MR4"
    }
  ]
}
```

Response:

```json
{
  "provider": "agy",
  "model": "gemini-4-hydrogen-low",
  "durationMs": 980,
  "summary": "Moved Probability Supervision to Thu 17 Dec 16:00 and added Fluid Dynamics Supervision Mon 14 Dec 11:00.",
  "operations": [
    {
      "op": "update",
      "eventId": "supo-1",
      "title": "Probability Supervision",
      "courseId": "c-prob",
      "start": "2026-12-17T16:00:00Z",
      "end": "2026-12-17T17:00:00Z",
      "location": "CMS MR4",
      "notes": null,
      "handInDeadline": null
    },
    {
      "op": "add",
      "eventId": null,
      "title": "Fluid Dynamics Supervision",
      "courseId": "c-fd",
      "start": "2026-12-14T11:00:00Z",
      "end": "2026-12-14T12:00:00Z",
      "location": null,
      "notes": null,
      "handInDeadline": null
    }
  ]
}
```

**Hand-in deadlines (v0.22).** Supervisions (in `existingSupervisions`, `PUT /v1/calendar/supervisions`, `gcal-sync`) and operations carry an optional ISO 8601 `handInDeadline` (`null`/omitted if none). *"Add Analysis supo Thursday 2pm, hand-in Tuesday 5pm"* sets both `start`/`end` and `handInDeadline` on one `add`; *"Move my Algebra hand-in to Wednesday 4pm"* is one `update` that changes only `handInDeadline`. Operations carry the full resulting state: an `update` that omits `handInDeadline` keeps the existing one. The model clears one with an empty string (the response then has `null`).

### `POST /v1/schedule/fetch-ical`

SSRF-safe helper that fetches a public `https://` `.ical`/`.ics` URL with `httpx` (20 s timeout, max 5 MB, up to 5 redirects; rejects non-HTTPS schemes and private/loopback/link-local/CGNAT IPs on the initial URL and every redirect hop).

```json
{
  "url": "https://www.timetable.cam.ac.uk/ical/example.ics"
}
```

Response:

```json
{
  "ical": "BEGIN:VCALENDAR\r\nVERSION:2.0\r\n...",
  "bytes": 18432
}
```

### `PUT /v1/calendar/supervisions`

Saves the owner's supervision events list (**supervisions only — no lectures**) to `/var/lib/mathsmaster/supervisions.json` and generates/persists a stable random `calendarToken` in `/var/lib/mathsmaster/calendar_token.txt` (chmod 600, never logged). Tracks per-event `SEQUENCE` numbers so moved/edited supervisions update cleanly in Google Calendar.

```json
{
  "events": [
    {
      "id": "supo-1",
      "title": "Probability Supervision",
      "courseId": "c-prob",
      "start": "2026-12-17T16:00:00Z",
      "end": "2026-12-17T17:00:00Z",
      "location": "CMS MR4",
      "notes": "Sheet 3 Q1-Q6",
      "handInDeadline": "2026-12-15T17:00:00Z"
    }
  ]
}
```

With `handInDeadline`, the `.ics` feed (and `gcal-sync`) add `Hand-in deadline: Tue 15 Dec 17:00` (UK time) to the supervision's description and emit a linked 15-minute `Hand-in: <title>` event at the deadline (id `<id>-handin`, so moves/deletes stay in sync). Invalid timestamps → 400 `bad_event`.

Response:

```json
{
  "saved": 1,
  "eventCount": 1,
  "feedPath": "/v1/calendar/supervisions.ics?token=cal_…",
  "updatedAt": "2026-12-11T22:50:00.000Z"
}
```

### `GET /v1/calendar/gcal-status`

Is instant Google Calendar push configured? `{"configured": true, "mode": "apps_script"|"service_account"|"none", "calendarName": "MathsMaster Supervisions"}`.

### `POST /v1/calendar/gcal-sync`

Body `{"supervisions": [...]}` (same event shape as `PUT /v1/calendar/supervisions`; omit to use the mirrored `schedule.json`). Full reconcile into Google Calendar (~1s). Returns `{"ok": true, "configured": true, "mode", "created", "updated", "deleted", "unchanged", "syncedAt"}`. If unconfigured: HTTP 200 `{"ok": false, "configured": false, "mode": "none", "error": "..."}`. Upstream failures: 502/504. Setup: `deploy/google-apps-script-gcal-bridge.js` (`MM_GCAL_WEBHOOK_URL`/`_SECRET`) or a service account (`MM_GCAL_SERVICE_ACCOUNT_FILE`/`MM_GCAL_CALENDAR_ID`).

### `GET /v1/calendar/supervisions-feed-info`

Returns the stable subscription `feedPath` (generating `calendar_token.txt` on first call if needed) and current supervision `eventCount` so the iPad app can display a 1-tap copyable URL for Google Calendar (*Other calendars → From URL*).

```json
{
  "feedPath": "/v1/calendar/supervisions.ics?token=cal_…",
  "eventCount": 1,
  "updatedAt": "2026-12-11T22:50:00.000Z"
}
```

### `GET /v1/calendar/supervisions.ics`

Public RFC 5545 `text/calendar; charset=utf-8` feed containing ONLY the user's supervisions (with stable `UID`s and incrementing `SEQUENCE`), gated by the secret `?token=<calendarToken>` query parameter verified in constant time (no Bearer header required; `401 unauthorized` if missing/invalid).

## Claude jobs

Batch work (`generate_cards`, `enhance_cards`) and fast interactive helpers (`check_attempt`, `transcribe`, `explain`) run on separate queues so long PDF card-generation jobs never block attempt checking or handwriting transcription.

Provider routing is configurable per lane (`MM_JOBS_RUNNER`, `MM_THREADS_RUNNER`, `MM_FAST_RUNNER`: `auto` | `agy` | `claude`). In `auto` mode the server uses Antigravity CLI (`agy`) whenever the binary and `~/.gemini/antigravity-cli/antigravity-oauth-token` are present, and falls back cleanly to Claude Code (`claude`) both at startup and at runtime (with a short cooldown, `MM_AGY_COOLDOWN_S`) if `agy` hits a quota limit, auth failure, or missing binary. Batch jobs run in a per-course workspace carrying the app adapter and `AI/card-guidelines.md` verbatim; fast-lane jobs and card threads use a lean prompt without the 15.5 KB batch guidelines. Output is validated on the server (`check_result` / `lint_html`) and fixed if needed.

Prerequisites: `library.json`, the course folder and `AI/card-guidelines.md` must be in the mirror, otherwise the request fails with `409` (`library_not_mirrored`, `course_not_mirrored`, `guidelines_missing`).

### `POST /v1/jobs`

```json
{
  "kind": "generate_cards",
  "courseId": "c-la",
  "params": {"lectures": "13-16", "instructions": "focus on the proofs"},
  "attachments": []
}
```

| kind | params | attachments | result |
|---|---|---|---|
| `generate_cards` | `lectures?` ("13-16"), `documents?` (paths under the course folder), `instructions?` | optional | `{cards[], report}` |
| `enhance_cards` | `cardIds?` (default: whole deck), `instructions?` | optional | `{changes[], report}` |
| `explain` | `cardId` or `card`, `question?` | optional | `{html}` |
| `check_attempt` | `cardId` or `card` (or `filename`, `questionNumber?`, `sheetHash?`), `instructions?` | **required**: the attempt as an image | `{verdict, summary, html, issues[], detectedWeaknesses?[]}` (multi-method Socratic check; consults cached `solutions.json` when available as sanity check only; optional `detectedWeaknesses` logs weaknesses automatically; for a single flashcard it is *selective*: shorthand and minor skipped steps are never logged, only major conceptual errors / wrong claims / fundamental proof gaps, at most 2 (`[]` for minor slips); sheet and exam-practice checks keep thorough logging) |
| `transcribe` | `mode?`: `card` (default) \| `math` \| `text` | **required**: the handwriting image | `{html, unclear[]}` |
| `prepare_solutions` | `filename`, `sheetHash?`, `documentPath?`, `questionText?`, `questionNumbers?` | optional (up to 12 sheet pages) | `{sheetHash, filename, provider, model, generatedAt, questionCount, questionNumbers[]}` (writes hidden `solutions/<sheetHash>.json`; never exposes raw solutions in job result) |

`card` is a card object (`{id, front, back, …}`) for cards not yet in the mirror. **Attachments** are `{"name": "attempt.png", "mediaType": "image/png", "data": "<base64>"}`; types `image/png`, `image/jpeg`, `image/heic`, `image/webp`, `application/pdf`, `text/plain`; at most 8, 25 MB each.

Returns `202` with the job object.

### `GET /v1/jobs/{job_id}`

```jsonc
{
  "id": "job_20261122T091403_ab12cd34",
  "kind": "generate_cards", "courseId": "c-la", "courseName": "Linear Algebra",
  "params": {"lectures": "13-16"}, "attachments": [],
  "status": "running",                    // queued | running | succeeded | failed | cancelled
  "queuePosition": null,                  // 1, 2, … while queued
  "createdAt": "…", "startedAt": "…", "finishedAt": null, "attempts": 1,
  "sessionId": "…",                       // the Claude Code session (for debugging)
  "progress": [{"t": "…", "text": "Reading course/Lecture notes/LA notes.pdf pp. 55-61"}],  // last 40 lines
  "result": null,                         // set when succeeded (shapes below)
  "checks": null,                         // {"passed": true, "problems": []} when succeeded
  "error": null,                          // {"code", "message"} when failed
  "usage": null,                          // {"costUsd", "durationMs", "numTurns"} as reported by Claude Code
  "scan": null,                           // scanned-PDF progress, see "Scanned and handwritten PDFs" (else null)
  "device": "iPad · Playgrounds"
}
```

Poll every few seconds while the job is on screen (the last `progress` line is the status line). A job that was running when the server restarted is re-queued (`attempts` goes up).

If problems remain after the fix rounds, the job still succeeds with `checks.passed: false` and the problems listed (and per-card `lint`), so the Inbox can flag them rather than lose the work.

**Result shapes**

```jsonc
// generate_cards — the Inbox job (DESIGN.md §4.5). The app stores it as Inbox/jobs/<jobID>.json.
{"cards": [{"id": "<uuid assigned by the server>", "front": "…", "back": "…", "label": "Theorem", "lecture": 14,
            "source": {"document": "Lecture notes/LA notes.pdf", "page": 61}, "tags": [], "status": "new",
            "origin": {"kind": "claude", "job": "job_…"}, "lint": []}],
 "report": {"summary": "…", "possibleErrors": [{"document": "…", "page": 12, "text": "…"}],
            "unclear": [{"document": "…", "page": 3, "reading": "…", "cardIndex": 0}], "notDone": ["…"]}}

// enhance_cards — proposals shown as diffs
{"changes": [{"cardId": "…", "front": "<full new text, if changed>", "back": "…", "summary": "…",
              "original": {"front": "…", "back": "…"},
              "checks": {"back": {"additionsOnly": true, "insertions": [{"offset": 120, "text": "<br><b>Intuition:</b> …"}]}},
              "additionsOnly": true}],
 "report": {…}}

// explain / transcribe
{"html": "…"}                       // transcribe also has "unclear": [...]

// check_attempt
{"verdict": "minor_issues", "summary": "…", "html": "…", "issues": [{"quote": "…", "problem": "…", "suggestion": "…"}],
 "detectedWeaknesses": [{"category": "missing_hypothesis", "concept": "Rank-nullity", "summary": "…"}]}
```

`source.document` paths are relative to the course folder. `insertions[].offset` is a character offset into the new text; deleting each inserted span gives back the original exactly (the additions-only rule, guidelines §6.2). HTML in every result uses the card subset with MathJax `\( \)` / `\[ \]`.

### Scanned and handwritten PDFs (`generate_cards`)

A PDF made of photos (Genius Scan, a phone camera: no text layer) can't be read by Claude Code, and its reader also refuses any PDF over about 20 MB. So for `generate_cards` the server probes every PDF in scope with poppler (`pdfinfo`, `pdftotext` on up to 12 sampled pages). A PDF with no text layer, or over `MM_PDF_DIRECT_MAX_MB` (18), is **never sent whole**: its pages are rendered to JPEGs (`pdftoppm`, long edge `MM_SCAN_LONG_EDGE` = 1600 px, quality `MM_SCAN_JPEG_QUALITY` = 80, about 0.2–0.4 MB each) a part at a time (`MM_SCAN_CHUNK_PAGES_AGY` = 18 pages when running on `agy`, `MM_SCAN_CHUNK_PAGES` = 13 pages on Claude), and the AI reads only those images, one process at a time. Each part stages 1 read-only look-behind page (`start-1`) and up to 2 read-only look-ahead pages (`end+1, end+2`), with an explicit boundary-ownership rule (finish any theorem/proof starting on primary pages onto look-ahead pages; skip continuations from the previous chunk). Each part also emits an optional `handoff` (`definitionsAndNotation`, `completedSpillovers`) that accumulates into a running course glossary (capped to 80 items) persisted in the job JSON so resuming a failed chunk keeps the full glossary. The parts' cards are merged in page order and repeated cards at the boundaries are dropped. The raw PDF is never sent; page images are deleted after each part. Other documents in scope (text PDFs) are handled by one ordinary pass first.

The plan and live progress are in `job.scan` (null for other jobs):

```jsonc
{
  "mode": "pages",
  "note": "Probability.pdf has no text layer (64 MB, 66 pages of photos), so the server is reading its page images instead. This can take a while (9 parts, one after the other).",
  "documents": [{"path": "Lecture notes/Probability.pdf", "pages": 66, "sizeBytes": 67108864, "reason": "no_text_layer"}],  // reason: no_text_layer | too_large
  "pagesTotal": 66, "pagesDone": 24,      // pages read so far (finished parts only)
  "partsTotal": 9, "partsDone": 3,
  "current": {"unit": 3, "label": "Pages 25–32 of 66 (part 4 of 9)", "first": 25, "last": 32},   // null when idle
  "etaSeconds": 1800,                     // estimate from the parts finished so far; null before the first one
  "units": [{"i": 0, "kind": "pages", "document": "…", "first": 1, "last": 8, "status": "done", "cards": 14, "attempts": 1, "durationS": 410, "error": null}]
}
```

A part that fails (Claude error, timeout, unusable output) is retried `MM_SCAN_CHUNK_RETRIES` (2) times; if it still fails, the job fails with `error.message` naming the pages, and every finished part stays on disk. `POST /v1/jobs/{id}/retry` continues from the first unfinished part. The same happens after a server restart (the running job is re-queued and skips finished parts). `claude_auth` / `claude_limit` fail the job at once, also resumable. A job the server can't render (`pdf_renderer_missing`: poppler-utils not installed, `pdf_unreadable`: damaged file or a page poppler can't render) fails with a message saying so.

### `GET /v1/jobs?status=&courseId=&limit=50`
Recent jobs, newest first, without `result`.

### `POST /v1/jobs/{job_id}/cancel`
Cancels a queued job, or stops a running one (the Claude process is killed). Returns the job.

### `POST /v1/jobs/{job_id}/retry`
Queues a `failed` or `cancelled` job again and returns it. A scanned-PDF job keeps the parts it already finished and continues with the first unfinished one; any other job simply runs again (`409 attachments_gone` if its attachments were already cleaned up, `409 not_retryable` if it isn't failed or cancelled).

## Claude threads

Every card has a thread, and every course has one (`threadId` = the card's id, or e.g. `course-<courseId>`; letters, digits, `-`, `_`, `.`). Each thread is one Claude Code session on the VPS, resumed for every message, so Claude remembers the conversation (DESIGN.md §5.3).

### `POST /v1/threads/{thread_id}`

```json
{
  "courseId": "c-la",
  "cardId": "57a4c06b-…",
  "message": "this step: why can we swap the sum and the integral?",
  "intent": "chat",
  "card": {"id": "57a4c06b-…", "front": "…", "back": "…"},
  "attachments": [{"name": "lasso.png", "mediaType": "image/png", "data": "…"}]
}
```

- `intent`: `chat` (default), `explain` (the *Explain* button) or `check_attempt` (*Check my attempt*: attach the handwriting).
- `card`: the card as the app has it now (including optional live metadata: `courseId`, `courseName`, `courseOrder`, `label`, `isBookwork`, `isRider`, `lecture`, `sourcePage`, `section`, `sourceDocument`, `tags`, `starred`, `flagged`, `poolTier`, `clearedCurrentPass`, `spotRepeatDue`); send it whenever it may differ from the mirror. Omit `cardId` for a course thread.
- `deckContext` *(optional)*: compact live deck context (`today`, `course` Exam Mastery summary, `otherCourses`, `documents`, `deckOutline`) so per-card chat can propose ordering, cross-course moves, source linking, pool-tier changes, spot-repeats, pass clearances, deletes, splits, and deck goals without file-tool round-trips.
- Pencil-written messages and lassoed regions go in `attachments` as images.

The response is `text/event-stream`:

```
event: run
data: {"runId": "run_…", "threadId": "57a4c06b-…", "sessionId": "…"}

event: status
data: {"text": "Reading course/Lecture notes/LA notes.pdf pp. 55-61"}

event: delta
data: {"text": "Because the series converges "}

event: done
data: {"runId": "run_…", "message": {…assistant message…}, "usage": {"costUsd": 0.12, "durationMs": 21000, "numTurns": 4}}
```

or, instead of `done`, `event: error` with `{"runId", "code", "message"}`. Each event has an `id:` (its sequence number). Comment lines (`: ping`) are heartbeats every 15 s.

The assistant message:

```jsonc
{
  "id": "run_…-a", "role": "assistant", "runId": "run_…", "at": "…",
  "text": "Because … \\( \\sum_n \\int f_n = \\int \\sum_n f_n \\) …",   // card HTML subset + MathJax
  "lint": [],
  "proposals": [{
    "id": "run_…-p1",
    "cardId": "57a4c06b-…",          // null = a new card
    "front": null, "back": "<full proposed back>", "label": null, "summary": "adds the dominated-convergence step",
    "original": {"front": "…", "back": "…"},
    "checks": {"back": {"additionsOnly": true, "insertions": [{"offset": 812, "text": "…"}]}},
    "additionsOnly": true,           // null for new cards
    "lint": []
  }]
}
```

Render `delta` text as it streams, then replace it with `message.text` on `done`. Proposals become *Apply* / *Keep talking* blocks; applying keeps the card id and review history and is stored as a revision. Write both the user's message and the reply into the library's `threads/<cardID>.jsonl`; that file is the user-facing record.

Only one message at a time per thread: a second POST while a reply is being written gets `409 thread_busy`.

**Dropped connections don't lose the reply.** The run continues on the server. Re-attach with `GET /v1/threads/{thread_id}/runs/{run_id}/events?after=<last event id>` (the run id is in the first `run` event and the `X-Run-Id` response header), or read the finished message from `GET /v1/threads/{thread_id}`.

### `GET /v1/threads/{thread_id}`

```json
{"id": "…", "courseId": "c-la", "cardId": "…", "createdAt": "…", "updatedAt": "…",
 "activeRunId": null, "messages": [{"id": "run_…-u", "role": "user", "text": "…", "intent": "chat", "attachments": ["01-lasso.png"], "at": "…", "runId": "run_…"}, {…assistant…}]}
```

A failed reply appears as an assistant message with `error: {code, message}` and empty `text`.

### `GET /v1/threads/{thread_id}/runs/{run_id}/events?after=-1`
Replays a run's events after the given sequence number, then follows it live until it ends. Runs are kept for an hour after they finish.

### `DELETE /v1/threads/{thread_id}`
Forgets the server's session for the thread; the next message starts a fresh Claude session (with full context again). The app's `threads/*.jsonl` is unaffected.

If a Claude Code session has been lost on the VPS (e.g. after moving servers), the server notices, starts a new session and includes the earlier messages of the thread.

## Errors

| Status | Code | Meaning |
|---|---|---|
| 400 | `bad_path` | path rejected (see Backup mirror) |
| 400 | `hash_mismatch` | body doesn't match `X-Content-SHA256` |
| 400 | `not_a_package`, `corrupt_package`, `empty_upload` | Anki upload problems (also appear as an import's `error`) |
| 400 | `bad_attachment`, `bad_audio`, `bad_url`, `blocked_url`, `bad_event`, `bad_timestamp`, `too_many_events`, `too_many_attachments`, `attachment_required`, `card_required`, `empty_message`, `bad_intent`, `bad_thread_id`, `bad_course_id`, `bad_kind` | request problems |
| 401 | `unauthorized` | missing/invalid/revoked token |
| 404 | `not_found`, `not_ready`, `unknown_course` | |
| 409 | `library_not_mirrored`, `course_not_mirrored`, `guidelines_missing` | sync first: Claude needs these files in the mirror |
| 409 | `path_conflict`, `thread_busy`, `course_mismatch` | |
| 413 | `too_large` | over `MM_MAX_UPLOAD_MB` (files/packages), `MM_MAX_JSON_BODY_MB` (40 MB JSON cap; multipart `detect-lectures` uses `MM_MAX_UPLOAD_MB`), 15 MB (sheet/theory pages or voice audio), 5 MB (`.ical` fetch), or 25 MB (attachments) |
| 422 | `invalid_request` | JSON body doesn't match the schema |

Job/thread failure codes (in `job.error.code` or the `error` event): `claude_auth` (Claude Code isn't signed in on the VPS), `claude_limit` (subscription usage limit reached: try later), `claude_missing` (Claude Code not installed), `timeout`, `bad_output` (no valid result file after the fix rounds), `claude_error`, `pdf_renderer_missing`, `pdf_unreadable`, `cancelled`, `interrupted`, `internal_error`.

## Limits

| | Default | Env var |
|---|---|---|
| File / package upload | 1024 MB | `MM_MAX_UPLOAD_MB` |
| Non-streaming JSON request body | 40 MB | `MM_MAX_JSON_BODY_MB` |
| Attachments | 8 per request, 25 MB each | — |
| Concurrent batch jobs | 1 | `MM_JOB_CONCURRENCY` |
| Concurrent fast jobs (`check_attempt`, `transcribe`, `explain`) | 2 | `MM_FAST_CONCURRENCY` |
| Concurrent thread replies | 2 | `MM_THREAD_CONCURRENCY` |
| Job timeout | 6 h | `MM_JOB_TIMEOUT_S` |
| Thread reply timeout | 30 min | `MM_THREAD_TIMEOUT_S` |
| Sheet question-detection / study / audio timeout | 45 s (120 s solve-first reasoning) | `MM_SHEETS_TIMEOUT_S`, `MM_STUDY_TIMEOUT_S`, `MM_AUDIO_TIMEOUT_S`, `MM_REASONING_TIMEOUT_S` |
| `.ical` URL fetch | 20 s timeout, 5 MB max, 5 redirects | — |
| Runtime `agy` → `claude` fallback cooldown | 300 s | `MM_AGY_COOLDOWN_S` |
| Fix rounds after failed checks | 2 | `MM_FIX_ROUNDS` |
| Scanned PDFs: pages per AI chunk | 13 (Claude) / 18 (`agy`) | `MM_SCAN_CHUNK_PAGES`, `MM_SCAN_CHUNK_PAGES_AGY` |
| Scanned PDFs: page image long edge / JPEG quality | 1600 px / 80 | `MM_SCAN_LONG_EDGE`, `MM_SCAN_JPEG_QUALITY` |
| PDF size sent whole (bigger ones are rendered to images) | 18 MB | `MM_PDF_DIRECT_MAX_MB` |
| Scanned PDFs: timeout of one part / retries | 40 min / 2 | `MM_SCAN_CHUNK_TIMEOUT_S`, `MM_SCAN_CHUNK_RETRIES` |
| Trash / unclaimed import retention | 30 days | `MM_TRASH_DAYS` |

## Not yet

Planned, not built in v1 (DESIGN.md roadmap):

- MathJax compile check and SVG → image rendering in the validator (the lint covers delimiters, braces, environments and tags meanwhile).
- `POST /v1/fsrs/optimize` (Phase 5) and Anki export (`.apkg`/TSV).
- Restoring from a nightly snapshot through the API (snapshots are restored on the VPS with restic; the API restores the current mirror).
- Claude can't read PencilKit `.drawing` files. Ink that matters for a request has to arrive as an image attachment; for whole-course context, the app could also mirror a flattened PDF/PNG of inked pages.
