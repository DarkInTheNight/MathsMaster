import SwiftUI
import UniformTypeIdentifiers

/// First run: pick (or create) the library folder in iCloud Drive (design plan §7.6).
struct WelcomeView: View {
    @Environment(LibraryStore.self) private var library
    private enum Pick { case existing, parent }
    @State private var picking = false
    @State private var pickMode: Pick = .existing
    @State private var parentFolder: URL?

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                Image(systemName: "books.vertical.fill")
                    .font(.system(size: 60))
                    .foregroundStyle(Theme.accent)
                    .padding(.top, 60)
                VStack(spacing: 10) {
                    Text("Welcome to MathsMaster")
                        .font(.largeTitle.bold())
                    Text("Your notes, example sheets and flashcards live as ordinary files in one folder you choose. Nothing is locked inside the app.")
                        .font(.title3)
                        .foregroundStyle(Theme.ink2)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 560)
                }
                Panel {
                    VStack(alignment: .leading, spacing: 14) {
                        step("1.circle.fill", "Tap **Create a new library**, pick a place such as **iCloud Drive**, then type a name here in the app (default **MathsMaster**).")
                        step("keyboard", "If your keyboard doesn't appear in the picker, choose iCloud Drive and use Create new library. The picker's own \"New folder\" box can't use the app's keyboard.")
                        step("2.circle.fill", "Do the same in every copy of the app (Playgrounds and the installed app). They all share this folder.")
                        step("icloud.and.arrow.down", "Tip: in the Files app, long-press the folder and choose **Keep Downloaded** so everything works offline.")
                    }
                }
                .frame(maxWidth: 560)
                VStack(spacing: 12) {
                    Button {
                        pickMode = .parent
                        picking = true
                    } label: {
                        Label("Create a new library", systemImage: "folder.badge.plus")
                            .font(.headline)
                            .frame(minWidth: 280)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .accessibilityIdentifier("welcome.createLibrary")
                    Button {
                        pickMode = .existing
                        picking = true
                    } label: {
                        Label("Choose an existing folder", systemImage: "folder")
                            .font(.headline)
                            .frame(minWidth: 280)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .accessibilityIdentifier("welcome.chooseFolder")
                }
            }
            .padding(32)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.background)
        .sheet(isPresented: Binding(get: { parentFolder != nil }, set: { if !$0 { parentFolder = nil } })) {
            if let parent = parentFolder {
              NameEntrySheet(title: "Name your library", placeholder: "Library name", confirmLabel: "Create",
                           message: "A folder with this name is created inside the place you picked. If it already exists, it is opened as it is.",
                           initialText: LibraryFolderCreator.defaultName) { name in
                Task { await library.createLibrary(named: name, in: parent) }
              }
            }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url):
                switch pickMode {
                case .existing: Task { await library.useFolder(url) }
                case .parent: parentFolder = url
                }
            case .failure(let error):
                AppLog.shared.error("Folder picker failed: \(error.localizedDescription)")
            }
        }
    }

    private func step(_ icon: String, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: icon).foregroundStyle(Theme.accent)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }
}
