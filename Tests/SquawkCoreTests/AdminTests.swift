import Foundation
import Testing

@testable import SquawkCore

@Suite struct AdminTests {
    @Test func theDirectorySurvivesARestart() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(Identifier.make())
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("state/directory.json")
        nonisolated(unsafe) var keys: JSON = .null
        try await Lab.run(dataFile: file) { lab in
            let created = try await lab.api("POST", "users", ["username": "grace"])
            #expect(created.status == 201)
            keys = try await lab.send("GET", "/jwks").json
        }
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        try await Lab.run(dataFile: file) { lab in
            #expect(await lab.service.store.directory.users.contains { $0.username == "grace" })
            let published = try await lab.send("GET", "/jwks").json
            #expect(published == keys)
        }
    }

    @Test func mistakesAreExplained() async throws {
        try await Lab.run { lab in
            let cases: [(String, String, JSON, Int)] = [
                ("POST", "users", ["username": "alice"], 409),
                ("POST", "users", ["username": " "], 400),
                ("PUT", "users/\(alice)", ["active": "yes"], 400),
                ("PUT", "users/nobody", ["active": true], 404),
                ("POST", "groups", ["name": "Admins"], 409),
                ("POST", "groups", ["name": "New", "memberIDs": ["nobody"]], 400),
                ("POST", "applications", ["name": "App", "scim": ["baseURL": "ftp://x"]], 400),
                ("PUT", "settings", ["automaticUserID": "nobody"], 400),
            ]
            for (method, path, body, expected) in cases {
                let answer = try await lab.api(method, path, body)
                #expect(answer.status == expected, "\(method) \(path)")
                #expect(answer.json["description"]?.string?.isEmpty == false)
            }
        }
    }

    @Test func otherSitesCannotUseTheAPI() async throws {
        try await Lab.run { lab in
            for headers in [["Sec-Fetch-Site": "cross-site"], ["Origin": "https://evil.example"]] {
                let refused = try await lab.send("POST", "/api/reset", headers: headers)
                #expect(refused.status == 403)
            }
            let allowed = try await lab.send("POST", "/api/reset", headers: ["Origin": lab.url])
            #expect(allowed.status == 204)
        }
    }

    @Test func theSCIMTokenIsNeverShown() async throws {
        try await Lab.run { lab in
            let app = try await lab.createApplication([
                "name": "App", "scim": ["baseURL": "https://app.example.com/scim/", "token": "top-secret"],
            ])
            let state = try await lab.api("GET", "state").text
            #expect(!state.contains("top-secret"))
            // An empty token in an edit leaves the saved one alone.
            try await lab.api("PUT", "applications/\(app.id)", ["scim": ["token": "", "automatic": false]])
            let saved = await lab.service.store.directory.application(app.id)?.scim
            #expect(saved?.token == "top-secret")
            #expect(saved?.baseURL == "https://app.example.com/scim")
        }
    }
}
