import SwiftUI

struct ContentView: View {
    @StateObject private var store = NotesStore()

    @State private var newText = ""
    @State private var editingNote: Note?
    @State private var lastError: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {

                if let lastError {
                    Text(lastError)
                        .foregroundStyle(.red)
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                }

                List {
                    ForEach(store.notes) { note in
                        Text(note.text)
                            .onTapGesture {
                                editingNote = note
                            }
                    }
                    .onDelete { indexSet in
                        Task {
                            await deleteNotes(at: indexSet)
                            await attemptSync()
                        }
                    }
                }

                TextEditor(text: $newText)
                    .frame(height: 100)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke())

                Button {
                    Task {
                        await addNote()
                        await attemptSync()
                    }
                } label: {
                    Text("Add Note")
                        .frame(maxWidth: .infinity, minHeight: 55)
                        .font(.headline)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding()
            .navigationTitle("Notes")
            .sheet(item: $editingNote) { note in
                EditNoteView(note: note) {
                    Task {
                        await store.update(note: note)
                        await attemptSync()
                    }
                }
            }
            .task {
                await attemptSync()
                await store.loadFromServerReplacingCache()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                Task {
                    await attemptSync()
                    await store.loadFromServerReplacingCache()
                }
            }
        }
    }

    @MainActor
    private func addNote() async {
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lastError = nil
        await store.add(text: trimmed)
        newText = ""
    }

    @MainActor
    private func deleteNotes(at indices: IndexSet) async {
        lastError = nil
        for index in indices {
            let id = store.notes[index].id
            await store.delete(id: id)
        }
    }

    @MainActor
    private func attemptSync() async {
        await store.syncPending()
    }
}
