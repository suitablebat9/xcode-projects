//
//  PendingOperation.swift
//  Notes
//
//
//

import Foundation

enum PendingOperation: Codable, Equatable, Identifiable {
    case add(text: String, clientId: String)
    case update(note: Note)
    case delete(id: String)

    var id: String {
        switch self {
        case .add(_, let clientId):
            return "add:\(clientId)"
        case .update(let note):
            return "update:\(note.id)"
        case .delete(let id):
            return "delete:\(id)"
        }
    }
}
