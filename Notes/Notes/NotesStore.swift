//
//  NotesStore.swift
//  Notes
//
//
//

import Foundation
import SwiftUI
import Combine

@MainActor
final class NotesStore: ObservableObject {
    @Published private(set) var notes: [Note] = []

    private let fileURL: URL
    private let opsURL: URL

    private var pending: [PendingOperation] = []

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        self.fileURL = docs.appendingPathComponent("notes-cache.json")
        self.opsURL = docs.appendingPathComponent("pending-ops.json")

        loadCache()
        loadPending()
    }

    func loadFromServerReplacingCache() async {
        do {
            let fetched = try await NotesAPI.fetch()
            notes = fetched
            saveCache()
        } catch {
            print("Fetch failed, using cache: \(error)")
        }
    }

    func add(text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        do {
            try await NotesAPI.add(text: trimmed)
            await loadFromServerReplacingCache()
        } catch {
            enqueue(.add(text: trimmed, clientId: UUID().uuidString))
            print("Queued add due to error: \(error)")
        }
    }

    func update(note: Note) async {
        if let idx = notes.firstIndex(where: { $0.id == note.id }) {
            notes[idx] = note
            saveCache()
        }

        do {
            try await NotesAPI.update(note: note)
            await loadFromServerReplacingCache()
        } catch {
            enqueue(.update(note: note))
            print("Queued update due to error: \(error)")
        }
    }

    func delete(id: String) async {
        notes.removeAll { $0.id == id }
        saveCache()

        do {
            try await NotesAPI.delete(id: id)
            await loadFromServerReplacingCache()
        } catch {
            enqueue(.delete(id: id))
            print("Queued delete due to error: \(error)")
        }
    }

    func syncPending() async {
        guard !pending.isEmpty else { return }
        var remaining: [PendingOperation] = []

        for op in pending {
            do {
                switch op {
                case .add(let text, _):
                    try await NotesAPI.add(text: text)
                case .update(let note):
                    try await NotesAPI.update(note: note)
                case .delete(let id):
                    try await NotesAPI.delete(id: id)
                }
            } catch {
                remaining.append(op)
                print("Sync op failed, keeping pending: \(op), error: \(error)")
            }
        }

        let hadPending = !pending.isEmpty
        pending = remaining
        savePending()

        if hadPending {
            await loadFromServerReplacingCache()
        }
    }

    // MARK: - Persistence

    private func loadCache() {
        do {
            let data = try Data(contentsOf: fileURL)
            let decoded = try JSONDecoder().decode([Note].self, from: data)
            self.notes = decoded
        } catch {
            self.notes = []
        }
    }

    private func saveCache() {
        do {
            let data = try JSONEncoder().encode(notes)
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            print("Failed to save cache: \(error)")
        }
    }

    private func loadPending() {
        do {
            let data = try Data(contentsOf: opsURL)
            let decoded = try JSONDecoder().decode([PendingOperation].self, from: data)
            self.pending = decoded
        } catch {
            self.pending = []
        }
    }

    private func savePending() {
        do {
            let data = try JSONEncoder().encode(pending)
            try data.write(to: opsURL, options: [.atomic])
        } catch {
            print("Failed to save pending ops: \(error)")
        }
    }

    private func enqueue(_ op: PendingOperation) {
        switch op {
        case .update(let note):
            pending.removeAll {
                if case .update(let existing) = $0 {
                    return existing.id == note.id
                }
                return false
            }
        case .delete(let id):
            pending.removeAll {
                switch $0 {
                case .update(let existing): return existing.id == id
                case .add: return false
                case .delete(let existingId): return existingId == id
                }
            }
        case .add:
            break
        }

        pending.append(op)
        savePending()
    }
}
