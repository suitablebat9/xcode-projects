//
//  EditNoteView.swift
//  Notes
//
//
//

import SwiftUI

struct EditNoteView: View {
    @Environment(\.dismiss) var dismiss
    @State var note: Note
    let onSave: () -> Void

    var body: some View {
        VStack {
            TextEditor(text: $note.text)
                .padding()
                .overlay(RoundedRectangle(cornerRadius: 8).stroke())

            Button("Save") {
                Task {
                    try await NotesAPI.update(note: note)
                    onSave()
                    dismiss()
                }
            }
            .buttonStyle(.borderedProminent)
            .frame(maxWidth: .infinity, minHeight: 55)
        }
        .padding()
    }
}
