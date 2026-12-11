import SwiftUI

/// Shown the first time an example sheet is opened: how will you answer it? (design plan §3.7)
/// The choice can be changed any time from the sheet menu; each format keeps its own pages.
struct AnswerFormatChooser: View {
    let model: EditorModel

    var body: some View {
        ScrollView {
            VStack(spacing: 26) {
                VStack(spacing: 8) {
                    Text(model.isPastPaper ? "How will you work through this paper?" : "How will you answer this sheet?")
                        .font(.largeTitle.bold())
                        .multilineTextAlignment(.center)
                    if model.isDetectingQuestions {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Detecting questions with AI…")
                        }
                        .font(.title3)
                        .foregroundStyle(Theme.ink2)
                    } else {
                        Text(foundLine)
                            .font(.title3)
                            .foregroundStyle(Theme.ink2)
                    }
                }
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 20) { cards }
                    VStack(spacing: 20) { cards }
                }
                Text("You can switch any time from the sheet menu. Each format keeps its own pages, so nothing you've written is ever lost.")
                    .font(.callout)
                    .foregroundStyle(Theme.ink2)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 560)
            }
            .padding(32)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.background)
    }

    private var foundLine: String {
        let noun = model.isPastPaper ? "paper" : "sheet"
        let found = model.layout?.questionNumbers.count ?? 0
        if found > 0 { return "\(model.document.title): found \(found) question\(found == 1 ? "" : "s") on the \(noun)." }
        return "\(model.document.title): no questions were found automatically; you can drag to mark them in a moment."
    }

    @ViewBuilder
    private var cards: some View {
        card(.print, symbol: "printer",
             headline: "Print",
             lines: ["Plain white A4 pages, back to back, that you write on and print.",
                     "Page edges and a margin guide stay on screen so you never write across a page break.",
                     "Number the questions yourself. The question you're on sits in a slim panel."])
        card(.perQuestion, symbol: "doc.on.doc",
             headline: "Per-question PDF",
             lines: ["Fresh pages for each question, for handing in online.",
                     "Pages are added as you write; unused ones are removed when you export.",
                     "Questions are joined in order, with “Question 3” labels and PDF bookmarks."])
    }

    private func card(_ format: AnswerFormat, symbol: String, headline: String, lines: [String]) -> some View {
        Button {
            model.setFormat(format)
        } label: {
            VStack(alignment: .leading, spacing: 14) {
                Image(systemName: symbol)
                    .font(.system(size: 34))
                    .foregroundStyle(Theme.accent)
                Text(headline).font(.title2.bold()).foregroundStyle(Theme.ink)
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(lines, id: \.self) { line in
                        HStack(alignment: .top, spacing: 8) {
                            Text("•").foregroundStyle(Theme.accent)
                            Text(line).foregroundStyle(Theme.ink2).multilineTextAlignment(.leading)
                        }
                        .font(.callout)
                    }
                }
                Spacer(minLength: 0)
                Text("Use \(headline)")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .foregroundStyle(.white)
                    .background(Theme.accent, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .padding(22)
            .frame(maxWidth: 380, minHeight: 330, alignment: .topLeading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous).strokeBorder(Theme.line))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(headline). \(lines.joined(separator: " "))")
    }
}
