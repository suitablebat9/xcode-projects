//
//  NotesAPI.swift
//  Notes
//
//
//


import Foundation

class NotesAPI {
    static let baseURL = "https://example.invalid"

    static func fetch() async throws -> [Note] {
        let url = URL(string: "\(baseURL)/notes")!
        let (data, response) = try await URLSession.shared.data(from: url)

        if let http = response as? HTTPURLResponse {
            if !(200...299).contains(http.statusCode) {
                let body = String(data: data, encoding: .utf8) ?? "<non-utf8>"
                throw NSError(domain: "NotesAPI", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode): \(body)"])
            }
        }

        do {
            return try JSONDecoder().decode([Note].self, from: data)
        } catch {
            let body = String(data: data, encoding: .utf8) ?? "<non-utf8>"
            print("Decoding failed. Body: \(body)")
            throw error
        }
    }

    static func add(text: String) async throws {
        let url = URL(string: "\(baseURL)/notes")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["text": text])
        _ = try await URLSession.shared.data(for: req)
    }

    static func update(note: Note) async throws {
        let url = URL(string: "\(baseURL)/notes/\(note.id)")!
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["text": note.text])
        _ = try await URLSession.shared.data(for: req)
    }

    static func delete(id: String) async throws {
        let url = URL(string: "\(baseURL)/notes/\(id)")!
        var req = URLRequest(url: url)
        req.httpMethod = "DELETE"
        _ = try await URLSession.shared.data(for: req)
    }
}
