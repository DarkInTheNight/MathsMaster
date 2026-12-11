import SwiftUI

/// Export PDF / Print: one options sheet (design plan §3.7, §3.8). Example sheets get their own form,
/// because what is exported depends on the answer format.
struct ExportSheet: View {
    let model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage(editorHandInNameKey) private var name = ""
    @State private var options = ExportOptions()
    @State private var pageCount = 0
    @State private var working = false
    @State private var result: EditorModel.ExportResult?

    init(model: EditorModel, handIn: Bool) {
        self.model = model
        var options = ExportOptions()
        options.handIn = handIn
        if model.isExampleSheet, let format = model.sheetFormat {
            // Clean pages: ink only, no template lines (a ruled page of paper would print its rules otherwise).
            options.templateLines = false
            options.footer = false
            options.handIn = format == .perQuestion
        } else {
            // Template lines are off by default for notebooks (dots and grids vanish on paper).
            options.templateLines = model.document.kind != .notebook
        }
        _options = State(initialValue: options)
    }

    private var sheetFormat: AnswerFormat? { model.isExampleSheet ? model.sheetFormat : nil }

    var body: some View {
        NavigationStack {
            Form {
                switch sheetFormat {
                case .print: printSections
                case .perQuestion: perQuestionSections
                case nil: documentSections
                }
                Section {
                    Button {
                        Task { await runExport() }
                    } label: {
                        Label(exportTitle, systemImage: "doc.richtext")
                    }
                    .disabled(working || pageCount == 0)
                    Button {
                        model.printPDF(options: options)
                    } label: {
                        Label("Print…", systemImage: "printer")
                    }
                    .disabled(working || pageCount == 0)
                    if working { ProgressView() }
                }
                if let result {
                    Section {
                        ShareLink(item: result.shareURL) {
                            Label("Share \(result.fileName)", systemImage: "square.and.arrow.up")
                        }
                    } footer: {
                        Text(result.libraryURL != nil ? "Also saved in MathsMaster › Exports. Use Share › Save to Files." : "Couldn't save a copy in Exports; share it instead.")
                    }
                }
            }
            .navigationTitle(sheetFormat == .perQuestion ? "Export answers" : "Export")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
            .onAppear { refreshPageCount() }
            .task {
                await model.ensureAllDrawingsLoaded()
                refreshPageCount()
            }
            .onChange(of: options) {
                result = nil
                refreshPageCount()
            }
        }
    }

    private var exportTitle: String {
        switch sheetFormat {
        case .print: return "Make PDF to print"
        case .perQuestion: return "Make PDF to hand in"
        case nil: return options.handIn ? "Make hand-in PDF" : "Export PDF"
        }
    }

    private func refreshPageCount() {
        pageCount = sheetFormat == nil ? model.pageIndices(for: options).count : model.sheetEntries(for: options).count
    }

    // MARK: Lecture notes, notebooks

    @ViewBuilder
    private var documentSections: some View {
        Section("Pages") {
            Picker("Pages", selection: $options.scope) {
                ForEach([ExportOptions.Scope.all, .current]) { scope in Text(scope.title).tag(scope) }
            }
            .pickerStyle(.segmented)
            Text("\(pageCount) page(s)").foregroundStyle(.secondary)
        }
        Section("Appearance") {
            Toggle("Template lines", isOn: $options.templateLines)
            Toggle("Highlighter", isOn: $options.highlighter)
            Toggle("All ink black", isOn: $options.allBlack)
            Toggle("Footer and page numbers", isOn: $options.footer)
        }
    }

    // MARK: Example sheets

    @ViewBuilder
    private var printSections: some View {
        Section {
            Picker("Pages", selection: $options.scope) {
                ForEach([ExportOptions.Scope.all, .current]) { scope in Text(scope.title).tag(scope) }
            }
            .pickerStyle(.segmented)
            Text("\(pageCount) A4 page(s)").foregroundStyle(.secondary)
        } header: {
            Text("Pages")
        } footer: {
            Text("Your ink on plain white A4, nothing else: no guides, no lines. Pages at the end that you never wrote on are left out.")
        }
        Section("Appearance") {
            Toggle("All ink black", isOn: $options.allBlack)
            Toggle("Highlighter", isOn: $options.highlighter)
            Toggle("Footer and page numbers", isOn: $options.footer)
        }
    }

    @ViewBuilder
    private var perQuestionSections: some View {
        Section {
            TextEntryField("Your name", text: $name, kind: .name)
        } header: {
            Text("Hand-in")
        } footer: {
            Text("File: \(model.exportFileName(options: options))")
        }
        Section {
            Picker("Pages", selection: $options.scope) {
                ForEach(ExportOptions.Scope.allCases) { scope in Text(scope.title).tag(scope) }
            }
            .pickerStyle(.segmented)
            Text("\(pageCount) page(s)").foregroundStyle(.secondary)
        } header: {
            Text("Questions")
        } footer: {
            Text("Questions in order, one after the other. Blank pages at the end of each question are removed.")
        }
        Section("Appearance") {
            Toggle("“Question 3” label on each question's first page", isOn: $options.questionLabels)
            Toggle("PDF bookmark for each question", isOn: $options.bookmarks)
            Toggle("Keep unanswered questions as a blank page", isOn: $options.includeUnanswered)
            Toggle("All ink black", isOn: $options.allBlack)
            Toggle("Footer and page numbers", isOn: $options.footer)
        }
    }

    private func runExport() async {
        working = true
        result = nil
        // Let the progress indicator appear before the (main-thread) rendering starts.
        try? await Task.sleep(for: .milliseconds(50))
        result = await model.export(options: options)
        working = false
    }
}
