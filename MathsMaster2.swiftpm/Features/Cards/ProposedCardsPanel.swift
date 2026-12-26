import SwiftUI
import WebKit

/// One previewable card proposal (from a chat, a mined sheet or the deck assistant).
struct ProposalDraft: Identifiable, Hashable {
    let id = UUID()
    var front: String
    var back: String
    var tags: [String]
    var lecture: Int?
    /// Small badge, e.g. "Q4" or a source reference.
    var badge: String?
    /// Why the card is worth knowing (mined cards).
    var note: String?
    /// v0.31: requested deck slot (1-indexed) / anchor card id.
    var courseOrder: Int?
    var insertAfterCardID: String?
    /// "Insert at #15" / "After #14", shown on the preview.
    var slotLabel: String?
    var selected = true
}

/// A compact, checkable list of proposed cards rendered inside a SINGLE auto-sizing `WKWebView`
/// (eliminates the 2×N `WKWebView` explosion when Deck Chat / Sheet Mining proposes many cards).
/// Used under every AI answer that carries `proposed_cards`, and by the deck assistant's "new cards" proposal.
/// Adding only appends new cards (sequential `courseOrder`); it never touches an existing card.
struct ProposalCardList: View {
    @Binding var drafts: [ProposalDraft]
    @State private var height: CGFloat = 120

    var body: some View {
        if !drafts.isEmpty {
            ProposalListWebView(
                drafts: drafts,
                onToggle: { index in
                    guard drafts.indices.contains(index) else { return }
                    drafts[index].selected.toggle()
                },
                onHeight: { h in
                    let target = max(60, h)
                    if abs(target - height) > 0.5 {
                        height = target
                    }
                }
            )
            .frame(height: height)
        }
    }
}

/// Single-`WKWebView` renderer for `ProposalCardList` using bundled offline MathJax 3.
private struct ProposalListWebView: UIViewRepresentable {
    let drafts: [ProposalDraft]
    let onToggle: (Int) -> Void
    let onHeight: (CGFloat) -> Void

    fileprivate struct PayloadItem: Codable, Equatable {
        var id: String
        var selected: Bool
        var slotLabel: String?
        var badge: String?
        var frontHTML: String
        var backHTML: String
        var note: String?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let c = context.coordinator
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(c.scheme, forURLScheme: "mm")
        config.userContentController.add(WeakProposalHandler(c), name: "height")
        config.userContentController.add(WeakProposalHandler(c), name: "toggle")

        let web = WKWebView(frame: .zero, configuration: config)
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.automaticallyAdjustsScrollIndicatorInsets = false
        web.scrollView.isScrollEnabled = false
        web.scrollView.bounces = false
        web.navigationDelegate = c
        c.web = web
        c.shellHTML = Self.shellHTML()
        web.loadHTMLString(c.shellHTML, baseURL: URL(string: "mm://app/"))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        let c = context.coordinator
        c.onToggle = onToggle
        c.onHeight = onHeight

        let contentSig = drafts.map { "\($0.id.uuidString)|\($0.front)|\($0.back)|\($0.slotLabel ?? "")|\($0.badge ?? "")|\($0.note ?? "")" }
        let selectedFlags = drafts.map(\.selected)

        if c.lastContentSig != contentSig {
            c.lastContentSig = contentSig
            c.lastSelectedFlags = selectedFlags
            c.renderedItems = drafts.map { d in
                PayloadItem(
                    id: d.id.uuidString,
                    selected: d.selected,
                    slotLabel: d.slotLabel,
                    badge: d.badge,
                    frontHTML: RichMathHTML.render(d.front, mode: .cardHTML),
                    backHTML: RichMathHTML.render(d.back, mode: .cardHTML),
                    note: d.note
                )
            }
            c.flushFull()
        } else if c.lastSelectedFlags != selectedFlags {
            c.lastSelectedFlags = selectedFlags
            for i in c.renderedItems.indices where i < selectedFlags.count {
                c.renderedItems[i].selected = selectedFlags[i]
            }
            c.flushSelectionOnly(selectedFlags)
        }
    }

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        coordinator.teardown(web)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let scheme = CardSchemeHandler()
        weak var web: WKWebView?
        var shellHTML = ""
        var lastContentSig: [String] = []
        var lastSelectedFlags: [Bool] = []
        fileprivate var renderedItems: [PayloadItem] = []
        var onToggle: (Int) -> Void = { _ in }
        var onHeight: (CGFloat) -> Void = { _ in }
        private var ready = false

        func teardown(_ webView: WKWebView) {
            ready = false
            webView.navigationDelegate = nil
            webView.configuration.userContentController.removeScriptMessageHandler(forName: "height")
            webView.configuration.userContentController.removeScriptMessageHandler(forName: "toggle")
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            ready = true
            flushFull()
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            ready = false
            guard !shellHTML.isEmpty else { return }
            webView.loadHTMLString(shellHTML, baseURL: URL(string: "mm://app/"))
        }

        func flushFull() {
            guard ready, let web else { return }
            guard let data = try? JSONEncoder().encode(renderedItems),
                  let json = String(data: data, encoding: .utf8) else { return }
            web.evaluateJavaScript("setCards(\(json))")
        }

        func flushSelectionOnly(_ flags: [Bool]) {
            guard ready, let web else { return }
            guard let data = try? JSONEncoder().encode(flags),
                  let json = String(data: data, encoding: .utf8) else { return }
            web.evaluateJavaScript("setSelection(\(json))")
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            switch message.name {
            case "height":
                if let h = message.body as? Double { onHeight(CGFloat(h)) }
                else if let h = message.body as? Int { onHeight(CGFloat(h)) }
            case "toggle":
                if let idx = message.body as? Int { onToggle(idx) }
                else if let idx = message.body as? Double { onToggle(Int(idx)) }
            default:
                break
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            action.navigationType == .linkActivated ? .cancel : .allow
        }
    }

    private final class WeakProposalHandler: NSObject, WKScriptMessageHandler {
        weak var target: WKScriptMessageHandler?
        init(_ target: WKScriptMessageHandler) { self.target = target }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            target?.userContentController(controller, didReceive: message)
        }
    }

    private static func shellHTML() -> String {
        """
        <!doctype html>
        <html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1">
        <style>
          :root {
            color-scheme: light dark;
            --bg: #F6F4EF;
            --ink: #1C1B19;
            --ink2: #6B6862;
            --accent: #1F7F74;
            --accent-soft: rgba(31, 127, 116, 0.13);
            --line: #E2DED6;
            --code-bg: rgba(28, 27, 25, 0.065);
          }
          @media (prefers-color-scheme: dark) {
            :root {
              --bg: #17171A;
              --ink: #F2F1EE;
              --ink2: #A3A09A;
              --accent: #5CC8B8;
              --accent-soft: rgba(92, 200, 184, 0.16);
              --line: #34343A;
              --code-bg: rgba(242, 241, 238, 0.10);
            }
          }
          * { box-sizing: border-box; }
          html, body {
            margin: 0; padding: 0;
            background: transparent;
            color: var(--ink);
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", sans-serif;
            font-size: 15px;
            line-height: 1.5;
            overflow: hidden;
            -webkit-text-size-adjust: none;
            -webkit-font-smoothing: antialiased;
          }
          #list {
            display: flex;
            flex-direction: column;
            gap: 10px;
            opacity: 0;
            transition: opacity 70ms ease-out;
          }
          #list.ready { opacity: 1; }
          .row {
            display: flex;
            align-items: flex-start;
            gap: 10px;
          }
          .check-btn {
            appearance: none;
            -webkit-appearance: none;
            background: transparent;
            border: none;
            padding: 2px 0;
            margin: 0;
            cursor: pointer;
            color: var(--accent);
            flex: 0 0 auto;
            -webkit-tap-highlight-color: transparent;
          }
          .row.skipped .check-btn { color: var(--ink2); }
          .card {
            flex: 1 1 auto;
            min-width: 0;
            background: var(--bg);
            border-radius: 12px;
            padding: 10px 12px;
            display: flex;
            flex-direction: column;
            gap: 6px;
            transition: opacity 120ms ease;
          }
          .row.skipped .card { opacity: 0.5; }
          .badges {
            display: flex;
            flex-wrap: wrap;
            gap: 6px;
          }
          .pill {
            font-size: 12px;
            font-weight: 700;
            padding: 2px 8px;
            border-radius: 999px;
            display: inline-flex;
            align-items: center;
            gap: 3px;
          }
          .pill-slot { background: var(--accent); color: #FFFFFF; }
          .pill-badge { background: var(--accent-soft); color: var(--accent); }
          .front { font-size: 15px; overflow-wrap: anywhere; }
          .back { font-size: 14px; overflow-wrap: anywhere; }
          .front > :first-child, .back > :first-child { margin-top: 0 !important; }
          .front > :last-child, .back > :last-child { margin-bottom: 0 !important; }
          .sep { border: none; border-top: 1px solid var(--line); margin: 2px 0; }
          .note {
            font-size: 12px;
            color: var(--ink2);
            display: flex;
            align-items: flex-start;
            gap: 5px;
          }
          p { margin: 0 0 0.5em; }
          ul, ol { padding-left: 1.4em; margin: 0.3em 0 0.5em; }
          li { margin: 0.18em 0; }
          code {
            font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
            font-size: 0.88em;
            background: var(--code-bg);
            padding: 0.1em 0.32em;
            border-radius: 5px;
          }
          mjx-container { color: inherit; display: inline-block; overflow: visible; }
          mjx-container svg { max-width: none !important; overflow: visible; }
          mjx-container[display="true"] {
            display: flex !important;
            justify-content: safe center;
            max-width: 100%;
            overflow-x: auto;
            overflow-y: hidden;
            -webkit-overflow-scrolling: touch;
            margin: 0.5em 0 !important;
            padding: 2px;
          }
        </style>
        <script>
          var mathJaxReady = false;
          var pendingSeq = null;
          var renderSeq = 0;
          var typesetChain = Promise.resolve();
          window.MathJax = {
            tex: {
              inlineMath: [['\\\\(', '\\\\)']],
              displayMath: [['\\\\[', '\\\\]']],
              processEscapes: true,
              processEnvironments: true
            },
            options: {
              enableMenu: false,
              skipHtmlTags: ['script', 'noscript', 'style', 'textarea', 'pre', 'code']
            },
            svg: { fontCache: 'local' },
            startup: {
              typeset: false,
              ready: function () {
                MathJax.startup.defaultReady();
                MathJax.startup.promise.then(function () {
                  mathJaxReady = true;
                  if (pendingSeq !== null) {
                    var s = pendingSeq;
                    pendingSeq = null;
                    queueTypeset(s);
                  }
                }).catch(function () {
                  mathJaxReady = true;
                  revealNow();
                });
              }
            }
          };
        </script>
        <script src="mm://app/mathjax.js" async></script>
        </head><body>
        <div id="list"></div>
        <script>
          var CHECK_ON = '<svg width="22" height="22" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true"><path d="M12 2C6.48 2 2 6.48 2 12s4.48 10 10 10 10-4.48 10-10S17.52 2 12 2zm-1.2 14.2L6.6 12l1.4-1.4 2.8 2.8 5.6-5.6 1.4 1.4-7 7z"/></svg>';
          var CHECK_OFF = '<svg width="22" height="22" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" aria-hidden="true"><circle cx="12" cy="12" r="9"/></svg>';

          function esc(s) {
            return String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
          }

          var lastHeight = -1;
          var reportQueued = false;
          function report() {
            reportQueued = false;
            if (!(window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.height)) return;
            var el = document.getElementById('list');
            var h = Math.ceil(Math.max(el.getBoundingClientRect().height, el.scrollHeight)) + 4;
            if (h > 0 && h !== lastHeight) {
              lastHeight = h;
              window.webkit.messageHandlers.height.postMessage(h);
            }
          }
          function scheduleReport() {
            if (!reportQueued) {
              reportQueued = true;
              requestAnimationFrame(report);
            }
          }
          if (typeof ResizeObserver !== 'undefined') {
            new ResizeObserver(scheduleReport).observe(document.getElementById('list'));
          }

          var revealTimer = null;
          function revealNow() {
            if (revealTimer) { clearTimeout(revealTimer); revealTimer = null; }
            var el = document.getElementById('list');
            if (!el.classList.contains('ready')) el.classList.add('ready');
            scheduleReport();
          }

          function hasMath(html) {
            return html.indexOf('\\\\(') !== -1 || html.indexOf('\\\\[') !== -1 || html.indexOf('\\\\begin{') !== -1;
          }

          function queueTypeset(seq) {
            typesetChain = typesetChain.then(function () {
              if (seq !== renderSeq) return;
              var el = document.getElementById('list');
              if (!window.MathJax || !MathJax.typesetPromise) {
                revealNow();
                return;
              }
              if (MathJax.typesetClear) {
                try { MathJax.typesetClear([el]); } catch (e) {}
              }
              return MathJax.typesetPromise([el]).then(function () {
                if (seq !== renderSeq) return;
                revealNow();
                setTimeout(scheduleReport, 40);
              }).catch(function () {
                if (seq !== renderSeq) return;
                revealNow();
              });
            });
          }

          function setCards(items) {
            var seq = ++renderSeq;
            var list = document.getElementById('list');
            var html = '';
            for (var i = 0; i < items.length; i++) {
              var it = items[i];
              var skipped = it.selected ? '' : ' skipped';
              var badges = '';
              if (it.slotLabel || it.badge) {
                badges = '<div class="badges">';
                if (it.slotLabel) badges += '<span class="pill pill-slot"># ' + esc(it.slotLabel) + '</span>';
                if (it.badge) badges += '<span class="pill pill-badge">' + esc(it.badge) + '</span>';
                badges += '</div>';
              }
              var note = it.note ? '<div class="note">💡 ' + esc(it.note) + '</div>' : '';
              html += '<div class="row' + skipped + '" data-idx="' + i + '">'
                + '<button type="button" class="check-btn" data-idx="' + i + '" aria-label="' + (it.selected ? 'Keep card' : 'Skip card') + '">'
                + (it.selected ? CHECK_ON : CHECK_OFF) + '</button>'
                + '<div class="card">' + badges
                + '<div class="front">' + it.frontHTML + '</div>'
                + '<hr class="sep">'
                + '<div class="back">' + it.backHTML + '</div>'
                + note + '</div></div>';
            }
            var needsMath = hasMath(html);
            if (needsMath) {
              list.classList.remove('ready');
              if (revealTimer) clearTimeout(revealTimer);
              revealTimer = setTimeout(revealNow, 1800);
            }
            list.innerHTML = html;
            if (!needsMath) {
              pendingSeq = null;
              revealNow();
              return;
            }
            if (mathJaxReady && window.MathJax && MathJax.typesetPromise) {
              pendingSeq = null;
              queueTypeset(seq);
            } else {
              pendingSeq = seq;
            }
          }

          function setSelection(flags) {
            var rows = document.querySelectorAll('#list .row');
            for (var i = 0; i < rows.length && i < flags.length; i++) {
              var sel = !!flags[i];
              rows[i].classList.toggle('skipped', !sel);
              var btn = rows[i].querySelector('.check-btn');
              if (btn) {
                btn.innerHTML = sel ? CHECK_ON : CHECK_OFF;
                btn.setAttribute('aria-label', sel ? 'Keep card' : 'Skip card');
              }
            }
          }

          document.addEventListener('click', function (e) {
            var btn = e.target.closest ? e.target.closest('.check-btn') : null;
            if (!btn) return;
            var idx = parseInt(btn.getAttribute('data-idx'), 10);
            if (!isNaN(idx) && window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.toggle) {
              window.webkit.messageHandlers.toggle.postMessage(idx);
            }
          });
        </script></body></html>
        """
    }
}

/// "Add to [Course] Deck": preview + 1-tap add for `proposed_cards` from any AI chat.
struct ProposedCardsPanel: View {
    let proposals: [VPSProposedCard]
    /// Course the chat belongs to; nil in a global chat, where the picker defaults to the course with most cards.
    var defaultCourseID: UUID?
    /// e.g. "Example sheet 3 Q4" appended to the card tags.
    var sourceTag: String?
    /// Optional lecture number per proposal (parallel to `proposals`), from the deck assistant.
    var lectures: [Int?] = []
    /// Deck-assistant style button: "Add N Cards" instead of "Add to <Course> Deck".
    var countedButton = false

    @Environment(CardStore.self) private var store
    @Environment(LibraryStore.self) private var library

    @State private var drafts: [ProposalDraft] = []
    @State private var courseID: UUID?
    @State private var addedCount: Int?
    @State private var isAdding = false

    private var courses: [Course] { library.manifest.courses.filter { !$0.archived } }
    private var selectedCount: Int { drafts.filter(\.selected).count }
    private var courseName: String { courseID.flatMap { library.manifest.course($0)?.name } ?? "a course" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "rectangle.stack.badge.plus").foregroundStyle(Theme.accent)
                Text(drafts.count == 1 ? "Antigravity made a flashcard" : "Antigravity made \(drafts.count) flashcards")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if defaultCourseID == nil || courses.count > 1 {
                    Menu {
                        ForEach(courses) { course in
                            Button(course.name) { courseID = course.id }
                        }
                    } label: {
                        Label(courseName, systemImage: "folder")
                            .font(.caption.weight(.semibold))
                    }
                }
            }
            ProposalCardList(drafts: $drafts)
            if let addedCount {
                Label("Added \(addedCount) card\(addedCount == 1 ? "" : "s") to \(courseName)", systemImage: "checkmark.seal.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.good)
            } else {
                Button {
                    Task { await add() }
                } label: {
                    Label(countedButton ? "Add \(selectedCount) Card\(selectedCount == 1 ? "" : "s")" : "Add to \(courseName) Deck",
                          systemImage: "plus.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(courseID == nil || selectedCount == 0 || isAdding)
            }
        }
        .padding(14)
        .background(Theme.accentSoft.opacity(0.6), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onAppear(perform: setup)
    }

    private func setup() {
        guard drafts.isEmpty else { return }
        drafts = proposals.enumerated().filter { $0.element.isUsable }.map { i, p in
            ProposalDraft(front: p.front, back: p.back, tags: p.tags, lecture: i < lectures.count ? lectures[i] : nil,
                          badge: p.sourceRef, note: nil,
                          courseOrder: p.courseOrder.flatMap { $0 >= 1 ? $0 : nil }, insertAfterCardID: p.insertAfterCardID,
                          slotLabel: slotLabel(for: p))
        }
        courseID = defaultCourseID ?? courses.max { store.cards(in: $0.id).count < store.cards(in: $1.id).count }?.id
    }

    private func slotLabel(for p: VPSProposedCard) -> String? {
        if let anchor = p.insertAfterCardID?.lowercased(),
           let n = store.cards(in: nil).first(where: { $0.id.uuidString.lowercased() == anchor })?.courseOrder {
            return "Insert after #\(n) (at #\(n + 1))"
        }
        if let n = p.courseOrder, n >= 1 { return "Insert at #\(n)" }
        return nil
    }

    private func add() async {
        guard !isAdding, let courseID else { return }
        isAdding = true
        defer { isAdding = false }
        let chosen = drafts.filter(\.selected).map {
            (front: $0.front, back: $0.back, tags: $0.tags, lecture: $0.lecture, courseOrder: $0.courseOrder, insertAfter: $0.insertAfterCardID)
        }
        let placed = DeckAssistant.makePlacedCards(courseID: courseID, proposals: chosen, existing: store.cards(in: courseID),
                                                   extraTags: sourceTag.map { [$0] } ?? [])
        await store.addPlacedCards(placed, courseID: courseID)
        addedCount = placed.count
    }
}
