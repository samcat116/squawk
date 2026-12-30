import Foundation
import NIOConcurrencyHelpers
import SwiftSCIM
import Testing
import Vapor

@testable import SquawkCore

/// Keeps resources in memory. The library around it reads, filters and patches them, so
/// what these tests see is what an application built on it would.
final class Shelf<Resource: SCIMResource>: Sendable {
    let items = NIOLockedValueBox<[String: Resource]>([:])
    let name: @Sendable (Resource) -> String
    let withID: @Sendable (Resource, String) -> Resource

    init(name: @escaping @Sendable (Resource) -> String, withID: @escaping @Sendable (Resource, String) -> Resource) {
        self.name = name
        self.withID = withID
    }

    var all: [Resource] { items.withLockedValue { Array($0.values) } }
    subscript(_ name: String) -> Resource? { all.first { self.name($0) == name } }

    func create(_ resource: Resource) throws -> Resource {
        guard self[name(resource)] == nil else { throw SCIMServerError.conflict(detail: "It exists") }
        let id = "remote-\(UUID().uuidString)"
        return items.withLockedValue { items in
            items[id] = withID(resource, id)
            return items[id]!
        }
    }

    func get(_ id: String) throws -> Resource {
        guard let item = items.withLockedValue({ $0[id] }) else {
            throw SCIMServerError.notFound(resourceType: "Resource", id: id)
        }
        return item
    }

    func replace(_ id: String, _ resource: Resource) throws -> Resource {
        _ = try get(id)
        let saved = withID(resource, id)
        items.withLockedValue { $0[id] = saved }
        return saved
    }

    func delete(_ id: String) throws {
        _ = try get(id)
        items.withLockedValue { $0[id] = nil }
    }

    func search(_ query: SCIMServerQuery) throws -> SCIMListResponse<Resource> {
        let found = try all.filter { item in
            try query.filter.map { try SCIMFilterEvaluator.evaluate($0, against: item) } ?? true
        }
        return SCIMListResponse(totalResults: found.count, resources: found, startIndex: 1, itemsPerPage: found.count)
    }
}

struct UserHandler: SCIMResourceHandler {
    static let endpoint = "Users"
    static let schemaURI = "urn:ietf:params:scim:schemas:core:2.0:User"
    let shelf: Shelf<SCIMUser>
    func create(_ resource: SCIMUser, context: SCIMRequestContext) throws -> SCIMUser { try shelf.create(resource) }
    func get(id: String, context: SCIMRequestContext) throws -> SCIMUser { try shelf.get(id) }
    func replace(id: String, with resource: SCIMUser, context: SCIMRequestContext) throws -> SCIMUser {
        try shelf.replace(id, resource)
    }
    func delete(id: String, context: SCIMRequestContext) throws { try shelf.delete(id) }
    func search(query: SCIMServerQuery, context: SCIMRequestContext) throws -> SCIMListResponse<SCIMUser> {
        try shelf.search(query)
    }
}

struct GroupHandler: SCIMResourceHandler {
    static let endpoint = "Groups"
    static let schemaURI = "urn:ietf:params:scim:schemas:core:2.0:Group"
    let shelf: Shelf<SCIMGroup>
    func create(_ resource: SCIMGroup, context: SCIMRequestContext) throws -> SCIMGroup { try shelf.create(resource) }
    func get(id: String, context: SCIMRequestContext) throws -> SCIMGroup { try shelf.get(id) }
    func replace(id: String, with resource: SCIMGroup, context: SCIMRequestContext) throws -> SCIMGroup {
        try shelf.replace(id, resource)
    }
    func delete(id: String, context: SCIMRequestContext) throws { try shelf.delete(id) }
    func search(query: SCIMServerQuery, context: SCIMRequestContext) throws -> SCIMListResponse<SCIMGroup> {
        try shelf.search(query)
    }
}

/// An application that accepts SCIM, built on the library Strato uses.
struct SCIMServer: Sendable {
    let url: String
    let users: Shelf<SCIMUser>
    let groups: Shelf<SCIMGroup>
    /// The requests it got, such as "PATCH /Users".
    let requests = NIOLockedValueBox<[String]>([])

    static func run(_ body: (SCIMServer) async throws -> Void) async throws {
        let port = try await Lab.freePort()
        let server = SCIMServer(
            url: "http://127.0.0.1:\(port)/scim/v2",
            users: Shelf(name: \.userName) { user, id in
                var user = user
                user.id = id
                return user
            },
            groups: Shelf(name: \.displayName) { group, id in
                var group = group
                group.id = id
                return group
            })
        let processor = SCIMRequestProcessor(
            configuration: SCIMProcessorConfiguration(baseURL: URL(string: server.url)!),
            authenticator: BearerTokenAuthenticator { token in
                guard token == "scim-token" else { throw SCIMServerError.unauthorized(detail: "Wrong token") }
                return SCIMAuthContext(principal: "dummy")
            })
        await processor.register(UserHandler(shelf: server.users))
        await processor.register(GroupHandler(shelf: server.groups))

        let app = try await Vapor.Application.make(.init(name: "testing", arguments: ["scim"]))
        app.logger.logLevel = .error
        app.http.server.configuration.hostname = "127.0.0.1"
        app.http.server.configuration.port = port
        for method: HTTPMethod in [.GET, .POST, .PUT, .PATCH, .DELETE] {
            app.on(method, "scim", "v2", "**", body: .collect(maxSize: "1mb")) { req -> Response in
                let path = String(req.url.path.dropFirst("/scim/v2".count))
                let endpoint = path.split(separator: "/").first.map(String.init) ?? ""
                server.requests.withLockedValue { $0.append("\(req.method) /\(endpoint)") }
                let query = URLComponents(string: req.url.string)?.queryItems ?? []
                let answer = await processor.process(
                    SCIMRequest(
                        method: SCIMHTTPMethod(rawValue: req.method.rawValue)!, path: path,
                        queryParameters: Dictionary(
                            query.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 }),
                        headers: Dictionary(
                            req.headers.map { ($0.name, $0.value) }, uniquingKeysWith: { $1 }),
                        body: req.body.data.map { Data(buffer: $0) }))
                return Response(
                    status: .init(statusCode: answer.statusCode),
                    headers: HTTPHeaders(answer.headers.map { ($0.key, $0.value) }),
                    body: answer.body.map { .init(data: $0) } ?? .empty)
            }
        }
        do {
            try await app.startup()
            try await body(server)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    func members(of group: String) -> Set<String> {
        let ids = Set((groups[group]?.members ?? []).compactMap(\.value))
        return Set(users.all.filter { ids.contains($0.id ?? "") }.map(\.userName))
    }
}

@Suite struct SCIMTests {
    static func connect(
        _ lab: Lab, _ server: SCIMServer, _ extra: [String: JSON] = [:]
    ) async throws -> SquawkCore.Application {
        var scim: [String: JSON] = ["baseURL": .string(server.url), "token": "scim-token", "automatic": false]
        scim.merge(extra) { $1 }
        return try await lab.createApplication(["name": "App", "scim": .object(scim)])
    }

    /// The problems it reports.
    static func sync(_ lab: Lab, _ app: SquawkCore.Application) async throws -> [String] {
        let answer = try await lab.api("POST", "applications/\(app.id)/sync")
        #expect(answer.status == 200)
        return (answer.json["problems"]?.array ?? []).compactMap(\.string)
    }

    @Test(arguments: [SCIMTarget.UpdateMethod.put, .patch])
    func changesReachTheApplication(_ method: SCIMTarget.UpdateMethod) async throws {
        try await SCIMServer.run { server in
            try await Lab.run { lab in
                let app = try await Self.connect(lab, server, ["updateMethod": .string(method.rawValue)])
                #expect(try await Self.sync(lab, app) == [])
                #expect(server.users.all.count == 6)
                #expect(server.users["alice"]?.externalId == alice)
                #expect(server.users["alice"]?.name?.familyName == "Moreau")
                #expect(server.users["alice"]?.emails?.first?.value == "alice@example.com")
                #expect(server.groups.all.count == 4)
                #expect(server.members(of: "Admins") == ["alice"])

                // Nothing changed, so nothing is sent.
                server.requests.withLockedValue { $0 = [] }
                #expect(try await Self.sync(lab, app) == [])
                #expect(server.requests.withLockedValue { $0 } == [])

                let remoteID = server.users["alice"]?.id
                try await lab.api(
                    "PUT", "users/\(alice)",
                    ["username": "alice.new", "familyName": "Martin", "email": "new@example.com", "active": false])
                try await lab.api("PUT", "groups/\(engineering)", ["name": "Platform", "memberIDs": [.string(bob)]])
                #expect(try await Self.sync(lab, app) == [])
                let changed = server.users["alice.new"]
                #expect(changed?.id == remoteID)
                #expect(changed?.active == false)
                #expect(changed?.name?.familyName == "Martin")
                #expect(changed?.name?.givenName == "Alice")
                #expect(changed?.emails?.map(\.value) == ["new@example.com"])
                #expect(server.members(of: "Platform") == ["bob"])
                #expect(server.groups["Engineering"] == nil)
                let expected = method == .patch ? "PATCH" : "PUT"
                #expect(server.requests.withLockedValue { $0 } == ["\(expected) /Users", "\(expected) /Groups"])

                try await lab.api("DELETE", "users/\(bob)")
                try await lab.api("DELETE", "groups/\(engineering)")
                #expect(try await Self.sync(lab, app) == [])
                #expect(server.users["bob"] == nil)
                #expect(server.groups["Platform"] == nil)
            }
        }
    }

    @Test func anExistingAccountIsTakenOver() async throws {
        try await SCIMServer.run { server in
            let existing = try server.users.create(SCIMUser(userName: "alice", displayName: "Old name"))
            try await Lab.run { lab in
                let app = try await Self.connect(lab, server)
                #expect(try await Self.sync(lab, app) == [])
                #expect(server.users["alice"]?.id == existing.id)
                #expect(server.users["alice"]?.externalId == alice)
                #expect(server.users["alice"]?.displayName == "Alice Moreau")
            }
        }
    }

    @Test func aLimitSendsOnlyThoseGroups() async throws {
        try await SCIMServer.run { server in
            try await Lab.run { lab in
                let limit: [String: JSON] = ["groupIDs": .array([.string(engineering)])]
                let app = try await Self.connect(lab, server, limit)
                #expect(try await Self.sync(lab, app) == [])
                let group = await lab.service.store.directory.groups.first { $0.id == engineering }
                #expect(server.users.all.count == group?.memberIDs.count)
                let groups: [String] = server.groups.all.map { $0.displayName }
                #expect(groups == ["Engineering"])

                // Leaving the group takes the account away.
                try await lab.api("PUT", "groups/\(engineering)", ["memberIDs": [.string(alice)]])
                #expect(try await Self.sync(lab, app) == [])
                let users: [String] = server.users.all.map { $0.userName }
                #expect(users == ["alice"])
            }
        }
    }

    @Test func automaticSyncsFollowEveryChange() async throws {
        try await SCIMServer.run { server in
            try await Lab.run { lab in
                _ = try await Self.connect(lab, server, ["automatic": true])
                let isFilled = try await eventually { server.groups.all.count == 4 }
                #expect(isFilled)
                try await Self.createTenAtOnce(lab)
                let arrived = try await eventually {
                    server.members(of: "Engineering").filter { $0.hasPrefix("new-") }.count == 10
                }
                #expect(arrived)
                #expect(server.users.all.count == 16)
            }
        }
    }

    /// Many at once must not create anybody twice.
    static func createTenAtOnce(_ lab: Lab) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for number in 0..<10 {
                group.addTask {
                    let person: JSON = [
                        "username": .string("new-\(number)"), "groupIDs": [.string(engineering)],
                    ]
                    try await lab.api("POST", "users", person)
                }
            }
            try await group.waitForAll()
        }
    }

    @Test func aResetComesBackToTheSameAccounts() async throws {
        try await SCIMServer.run { server in
            try await Lab.run { lab in
                let app = try await Self.connect(lab, server)
                _ = try await Self.sync(lab, app)
                let before = server.users["alice"]?.id
                try await lab.api("POST", "users", ["username": "extra"])
                try await lab.api("PUT", "users/\(alice)", ["active": false])
                _ = try await Self.sync(lab, app)
                try await lab.api("POST", "reset")
                #expect(try await Self.sync(lab, app) == [])
                #expect(server.users["alice"]?.id == before)
                #expect(server.users["alice"]?.active == true)
                #expect(server.users["extra"] == nil)
            }
        }
    }

    @Test func problemsAreReportedAndRecovered() async throws {
        try await SCIMServer.run { server in
            try await Lab.run { lab in
                let app = try await Self.connect(lab, server, ["token": "wrong"])
                let refused = try await Self.sync(lab, app)
                // It stops at the first 401 instead of failing once per person.
                #expect(refused.count == 1)
                #expect(refused.first?.contains("401") == true)
                #expect(server.users.all.isEmpty)

                try await lab.api("PUT", "applications/\(app.id)", ["scim": ["token": "scim-token"]])
                #expect(try await Self.sync(lab, app) == [])

                // Deleted behind our back: one sync says so and holds bob's groups back,
                // the next makes everything again.
                try server.users.delete(#require(server.users["bob"]?.id))
                try await lab.api("PUT", "users/\(bob)", ["scimAttributes": ["title": "Lead"]])
                let gone = try await Self.sync(lab, app)
                #expect(gone.first?.contains("bob: the application no longer has it") == true)
                #expect(try await Self.sync(lab, app) == [])
                #expect(server.users["bob"]?.title == "Lead")
                #expect(server.members(of: "Engineering").contains("bob"))
            }
        }
    }

    @Test func aServerThatIsDownIsReportedOnce() async throws {
        try await Lab.run { lab in
            let port = try await Lab.freePort()
            let app = try await lab.createApplication([
                "name": "App", "scim": ["baseURL": .string("http://127.0.0.1:\(port)"), "automatic": false],
            ])
            #expect(try await Self.sync(lab, app).count == 1)
        }
    }

    @Test func anyRequestCanBeSent() async throws {
        try await SCIMServer.run { server in
            try await Lab.run { lab in
                let app = try await Self.connect(lab, server)
                let body: JSON = [
                    "schemas": ["urn:ietf:params:scim:schemas:core:2.0:User"], "userName": "by-hand",
                ]
                let answer = try await lab.api(
                    "POST", "applications/\(app.id)/scim",
                    ["method": "POST", "path": "/Users", "body": body])
                #expect(answer.json["status"] == 201)
                #expect(server.users["by-hand"] != nil)
            }
        }
    }
}
