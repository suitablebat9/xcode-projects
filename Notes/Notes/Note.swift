//
//  Note.swift
//  Notes
//
//
//


import Foundation

struct Note: Identifiable, Codable, Equatable {
    let id: String
    var text: String
    // If you kept timestamp optional earlier, include it here too:
    // var timestamp: Double? = nil
}
