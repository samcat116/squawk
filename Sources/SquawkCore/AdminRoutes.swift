import Foundation
import Vapor

/// The API behind the console. Everything the console does is one of these calls, so
/// scripts and tests can do it too.
struct AdminRoutes: RouteCollection {
    let service: Service

    func boot(routes: any RoutesBuilder) throws {
        let api = routes.grouped("api").grouped(SameOriginOnly())
        api.get("state", use: state)
        api.get("activity", use: activity)
        api.delete("activity") { _ in
            await service.log.clear()
            return HTTPStatus.noContent
        }

        api.post("users", use: createUser)
        api.post("users", "random", use: createRandomUsers)
        api.put("users", ":id", use: updateUser)
        api.delete("users", ":id", use: deleteUser)

        api.post("groups", use: createGroup)
        api.put("groups", ":id", use: updateGroup)
        api.delete("groups", ":id", use: deleteGroup)

        api.post("applications", use: createApplication)
        api.put("applications", ":id", use: updateApplication)
        api.delete("applications", ":id", use: deleteApplication)
        api.post("applications", ":id", "sync") { req in
            try await service.provisioner.sync(applicationID: application(req).id).response()
        }
        api.post("applications", ":id", "forget", use: forgetLinks)
        api.post("applications", ":id", "scim", use: sendSCIM)

        api.post("signals", use: sendSignal)
        api.post("signals", "resend", use: resend)
        api.put("streams", ":id", use: updateStream)
        api.delete("streams", ":id", use: deleteStream)

        api.put("settings", use: updateSettings)
        api.post("keys", "rotate") { _ in
            try await service.store.rotateKeys()
            return HTTPStatus.noContent
        }
        api.post("reset") { _ in
            try await service.store.resetPeople()
            await service.provisioner.directoryChanged()
            return HTTPStatus.noContent
        }
    }

    // MARK: - Reading

    struct ApplicationView: Encodable {
        var application: Application
        var hasSCIMToken: Bool
        /// Users and groups that differ from what the application was sent.
        var unsynced: Int
        var provisioned: Int
    }

    struct StreamView: Encodable {
        var id: String
        var applicationID: String
        var createdAt: Date
        var description: String?
        var pushURL: String?
        var status: SSFStream.Status
        var statusReason: String?
        var events: [String]
        var pending: Int
        var removedSubjects: [JSONValue]
    }

    struct State: Encodable {
        var issuer: String
        var users: [User]
        var groups: [Group]
        var applications: [ApplicationView]
        var streams: [StreamView]
        var settings: Settings
        var events: [EventKind]
        var keyIDs: [String]
        /// Application ID, then user ID, then the ID that the application gave.
        var remoteUserIDs: [String: [String: String]]
    }

    func state(_ req: Request) async throws -> Response {
        let directory = await service.store.directory
        return try State(
            issuer: service.issuer, users: directory.users, groups: directory.groups,
            applications: directory.applications.map { view($0, in: directory) },
            streams: directory.streams.map {
                StreamView(
                    id: $0.id, applicationID: $0.applicationID, createdAt: $0.createdAt, description: $0.description,
                    pushURL: $0.pushURL, status: $0.status, statusReason: $0.statusReason, events: $0.eventsDelivered,
                    pending: $0.pending.count, removedSubjects: $0.removedSubjects)
            },
            settings: directory.settings, events: EventCatalog.kinds, keyIDs: directory.keys.map(\.id),
            remoteUserIDs: directory.scimLinks.mapValues { $0.users.mapValues(\.remoteID) }
        ).response()
    }

    private func view(_ application: Application, in directory: Directory) -> ApplicationView {
        let links = directory.scimLinks[application.id] ?? SCIMLinks()
        let off = application.scim.baseURL.isEmpty
        var shown = application
        // It opens the application, and nobody has to copy it from here.
        shown.scim.token = ""
        return ApplicationView(
            application: shown, hasSCIMToken: !application.scim.token.isEmpty,
            unsynced: off
                ? 0
                : SCIMResources.userChanges(for: application, in: directory).count
                    + SCIMResources.groupChanges(for: application, in: directory).count,
            provisioned: links.users.count + links.groups.count)
    }

    func activity(_ req: Request) async throws -> Response {
        try await service.log.entries(after: req.query["after"] ?? 0).response()
    }

    // MARK: - People

    /// Fields that are left out keep their value, or get the default in a new object.
    private func decode<Value: Codable>(_ body: JSONValue, over current: Value) throws -> Value {
        let encoder = JSONEncoder()
        let fields = try JSONValue(parsing: encoder.encode(current)).object ?? [:]
        var given = body.object ?? [:]
        given["id"] = nil
        do {
            return try JSONDecoder().decode(
                Value.self, from: JSONValue.object(fields.overlaid(with: given)).encoded())
        } catch let error as DecodingError {
            throw Abort(.badRequest, reason: Self.explain(error))
        }
    }

    private static func explain(_ error: DecodingError) -> String {
        switch error {
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .keyNotFound(_, let context),
            .dataCorrupted(let context):
            let path = context.codingPath.map(\.stringValue).joined(separator: ".")
            return "\(path.isEmpty ? "The body" : path) has the wrong type"
        @unknown default: return "The body can't be read"
        }
    }

    private static func check(_ user: User, in directory: Directory) throws {
        guard !user.username.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw Abort(.badRequest, reason: "A person needs a username")
        }
        guard !directory.users.contains(where: { $0.id != user.id && $0.username == user.username }) else {
            throw Abort(.conflict, reason: "Somebody already has the username \(user.username)")
        }
    }

    /// `groupIDs` in the body sets the groups of the person at the same time.
    private static func setGroups(_ body: JSONValue, of userID: String, in directory: inout Directory) {
        guard let ids = body["groupIDs"]?.array?.compactMap(\.string) else { return }
        for index in directory.groups.indices {
            let wanted = ids.contains(directory.groups[index].id)
            let has = directory.groups[index].memberIDs.contains(userID)
            if wanted, !has { directory.groups[index].memberIDs.append(userID) }
            if !wanted, has { directory.groups[index].memberIDs.removeAll { $0 == userID } }
        }
    }

    func createUser(_ req: Request) async throws -> Response {
        let body = try req.jsonBody()
        let user = try decode(body, over: User(username: ""))
        try await service.store.update { directory in
            try Self.check(user, in: directory)
            directory.users.append(user)
            Self.setGroups(body, of: user.id, in: &directory)
        }
        await service.provisioner.directoryChanged()
        return try user.response(.created)
    }

    func createRandomUsers(_ req: Request) async throws -> Response {
        let body = try req.jsonBody()
        let count = min(max(body["count"]?.int ?? 1, 1), 1000)
        let users = try await service.store.update { directory -> [User] in
            var taken = Set(directory.users.map(\.username))
            let new = (0..<count).map { _ in
                let user = SampleData.randomUser(avoiding: taken)
                taken.insert(user.username)
                return user
            }
            directory.users += new
            for user in new { Self.setGroups(body, of: user.id, in: &directory) }
            return new
        }
        await service.provisioner.directoryChanged()
        return try users.response(.created)
    }

    func updateUser(_ req: Request) async throws -> Response {
        let body = try req.jsonBody()
        let id = req.parameters.get("id")
        guard let current = await service.store.directory.user(id) else { throw Abort(.notFound) }
        let user = try decode(body, over: current)
        try await service.store.update { directory in
            guard let index = directory.users.firstIndex(where: { $0.id == user.id }) else { throw Abort(.notFound) }
            try Self.check(user, in: directory)
            directory.users[index] = user
            Self.setGroups(body, of: user.id, in: &directory)
        }
        await service.provisioner.directoryChanged()
        return try user.response()
    }

    func deleteUser(_ req: Request) async throws -> HTTPStatus {
        let id = req.parameters.get("id")
        try await service.store.update { directory in
            guard directory.user(id) != nil else { throw Abort(.notFound) }
            directory.users.removeAll { $0.id == id }
            for index in directory.groups.indices { directory.groups[index].memberIDs.removeAll { $0 == id } }
            if directory.settings.automaticUserID == id { directory.settings.automaticUserID = nil }
        }
        await service.provisioner.directoryChanged()
        return .noContent
    }

    // MARK: - Groups

    private static func check(_ group: Group, in directory: Directory) throws {
        guard !group.name.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw Abort(.badRequest, reason: "A group needs a name")
        }
        guard !directory.groups.contains(where: { $0.id != group.id && $0.name == group.name }) else {
            throw Abort(.conflict, reason: "There is already a group named \(group.name)")
        }
        guard group.memberIDs.allSatisfy({ directory.user($0) != nil }) else {
            throw Abort(.badRequest, reason: "One of the members isn't in the directory")
        }
    }

    func createGroup(_ req: Request) async throws -> Response {
        let group = try decode(try req.jsonBody(), over: Group(name: ""))
        try await service.store.update { directory in
            try Self.check(group, in: directory)
            directory.groups.append(group)
        }
        await service.provisioner.directoryChanged()
        return try group.response(.created)
    }

    func updateGroup(_ req: Request) async throws -> Response {
        let body = try req.jsonBody()
        let id = req.parameters.get("id")
        guard let current = await service.store.directory.groups.first(where: { $0.id == id }) else {
            throw Abort(.notFound)
        }
        let group = try decode(body, over: current)
        try await service.store.update { directory in
            guard let index = directory.groups.firstIndex(where: { $0.id == group.id }) else { throw Abort(.notFound) }
            try Self.check(group, in: directory)
            directory.groups[index] = group
        }
        await service.provisioner.directoryChanged()
        return try group.response()
    }

    func deleteGroup(_ req: Request) async throws -> HTTPStatus {
        let id = req.parameters.get("id")
        try await service.store.update { directory in
            guard directory.groups.contains(where: { $0.id == id }) else { throw Abort(.notFound) }
            directory.groups.removeAll { $0.id == id }
            for index in directory.applications.indices {
                directory.applications[index].scim.groupIDs?.removeAll { $0 == id }
            }
        }
        await service.provisioner.directoryChanged()
        return .noContent
    }

    // MARK: - Applications

    private func application(_ req: Request) async throws -> Application {
        guard let application = await service.store.directory.application(req.parameters.get("id")) else {
            throw Abort(.notFound, reason: "There is no such application")
        }
        return application
    }

    private static func check(_ application: inout Application, in directory: Directory) throws {
        if application.name.isEmpty { throw Abort(.badRequest, reason: "An application needs a name") }
        if application.clientID.isEmpty { application.clientID = Identifier.make() }
        let id = application.id
        let clientID = application.clientID
        guard !directory.applications.contains(where: { $0.id != id && $0.clientID == clientID }) else {
            throw Abort(.conflict, reason: "Another application has the client ID \(clientID)")
        }
        if let text = application.signInURL?.trimmingCharacters(in: .whitespaces) {
            application.signInURL = text.isEmpty ? nil : text
            let url = URLComponents(string: text)
            guard text.isEmpty || ["http", "https"].contains(url?.scheme?.lowercased()) && url?.host?.isEmpty == false
            else { throw Abort(.badRequest, reason: "The sign-in address must be an http or https URL") }
        }
        application.scim.baseURL = application.scim.baseURL.trimmingCharacters(in: .whitespaces).trimmingSuffix("/")
        let url = application.scim.baseURL
        guard url.isEmpty || ["http", "https"].contains(URL(string: url)?.scheme ?? "") else {
            throw Abort(.badRequest, reason: "The SCIM address must start with http:// or https://")
        }
    }

    func createApplication(_ req: Request) async throws -> Response {
        let body = try req.jsonBody()
        let new = try decode(nestedSCIM(body, over: SCIMTarget()), over: Application(name: "", clientID: ""))
        let saved = try await service.store.update { directory in
            var application = new
            try Self.check(&application, in: directory)
            directory.applications.append(application)
            return application
        }
        await service.provisioner.directoryChanged()
        return try saved.response(.created)
    }

    func updateApplication(_ req: Request) async throws -> Response {
        let current = try await application(req)
        let changed = try decode(nestedSCIM(try req.jsonBody(), over: current.scim), over: current)
        let saved = try await service.store.update { directory in
            var application = changed
            try Self.check(&application, in: directory)
            guard let index = directory.applications.firstIndex(where: { $0.id == application.id }) else {
                throw Abort(.notFound)
            }
            // Another address is another system, which knows none of these IDs.
            if application.scim.baseURL != directory.applications[index].scim.baseURL {
                directory.scimLinks[application.id] = nil
            }
            directory.applications[index] = application
            return application
        }
        await service.provisioner.directoryChanged()
        return try saved.response()
    }

    /// The same rule for the fields inside `scim`. An empty token means that it stays.
    private func nestedSCIM(_ body: JSONValue, over current: SCIMTarget) throws -> JSONValue {
        guard var fields = body.object, var scim = fields["scim"]?.object else { return body }
        if scim["token"]?.string?.isEmpty == true { scim["token"] = nil }
        let merged = try decode(.object(scim), over: current)
        fields["scim"] = try JSONValue(parsing: JSONEncoder().encode(merged))
        // Encoding leaves out a nil, which must replace the groups chosen before.
        if merged.groupIDs == nil {
            fields["scim"] = .object((fields["scim"]?.object ?? [:]).merging(["groupIDs": .null]) { $1 })
        }
        return .object(fields)
    }

    func deleteApplication(_ req: Request) async throws -> HTTPStatus {
        let id = try await application(req).id
        try await service.store.update { directory in
            directory.applications.removeAll { $0.id == id }
            directory.streams.removeAll { $0.applicationID == id }
            directory.scimLinks[id] = nil
        }
        return .noContent
    }

    /// For an application whose data was wiped: the next sync creates everything again.
    func forgetLinks(_ req: Request) async throws -> HTTPStatus {
        let id = try await application(req).id
        try await service.store.update { $0.scimLinks[id] = nil }
        return .noContent
    }

    func sendSCIM(_ req: Request) async throws -> Response {
        let application = try await application(req)
        guard !application.scim.baseURL.isEmpty else {
            throw Abort(.badRequest, reason: "\(application.name) has no SCIM address")
        }
        let body = try req.jsonBody()
        let method = body["method"]?.string?.uppercased() ?? "GET"
        guard ["GET", "POST", "PUT", "PATCH", "DELETE"].contains(method) else {
            throw Abort(.badRequest, reason: "Unknown method \(method)")
        }
        let answer = await service.provisioner.send(
            method: method, path: body["path"]?.string ?? "", body: body["body"], to: application)
        return .json([
            "status": answer.status.map { .int($0) } ?? .null, "body": answer.body ?? .null,
            "problem": answer.problem.map { .string($0) } ?? .null,
        ])
    }

    // MARK: - Signals

    func sendSignal(_ req: Request) async throws -> Response {
        let body = try req.jsonBody()
        guard let type = body["type"]?.string, !type.isEmpty else {
            throw Abort(.badRequest, reason: "Which event? type is missing")
        }
        guard let subject = body["subject"], subject["format"]?.string != nil else {
            throw Abort(.badRequest, reason: "The subject needs a format")
        }
        var payload = body["payload"]?.object ?? [:]
        if body["timestamp"]?.bool ?? true, payload["event_timestamp"] == nil {
            payload["event_timestamp"] = .int(Int(Date().timeIntervalSince1970))
        }
        let fault = try body["fault"]?.string.map { name in
            guard let fault = TokenFault(rawValue: name) else {
                throw Abort(.badRequest, reason: "Unknown fault \(name)")
            }
            return fault
        }
        let signal = Transmitter.Signal(
            type: type, subject: subject, payload: payload, fault: fault, force: body["force"]?.bool ?? false)
        let chosen = body["streamIDs"]?.array?.compactMap(\.string)
        let streams = await service.store.directory.streams.filter { chosen?.contains($0.id) ?? true }
        guard !streams.isEmpty else {
            throw Abort(.conflict, reason: "No application has made a stream to send this on")
        }
        var deliveries: [Transmitter.Delivery] = []
        for stream in streams { deliveries.append(try await service.transmitter.send(signal, to: stream)) }
        return try deliveries.response()
    }

    func resend(_ req: Request) async throws -> Response {
        let id = try req.jsonBody()["activityID"]?.int ?? 0
        guard let entry = await service.log.entry(id), let token = entry.token else {
            throw Abort(.notFound, reason: "That event is no longer in the log")
        }
        guard let stream = await service.store.directory.streams.first(where: { $0.id == entry.streamID }) else {
            throw Abort(.conflict, reason: "Its stream is gone")
        }
        return try await service.transmitter.resend(token, summary: "\(entry.title) (again)", to: stream).response()
    }

    private func stream(_ req: Request) async throws -> SSFStream {
        let id = req.parameters.get("id")
        guard let stream = await service.store.directory.streams.first(where: { $0.id == id }) else {
            throw Abort(.notFound, reason: "There is no such stream")
        }
        return stream
    }

    func updateStream(_ req: Request) async throws -> HTTPStatus {
        let stream = try await stream(req)
        let body = try req.jsonBody()
        guard let status = body["status"]?.string.flatMap(SSFStream.Status.init(rawValue:)) else {
            throw Abort(.badRequest, reason: "status must be enabled, paused or disabled")
        }
        try await service.transmitter.setStatus(status, reason: body["reason"]?.string, of: stream)
        return .noContent
    }

    func deleteStream(_ req: Request) async throws -> HTTPStatus {
        let id = try await stream(req).id
        try await service.store.update { $0.streams.removeAll { $0.id == id } }
        return .noContent
    }

    func updateSettings(_ req: Request) async throws -> Response {
        let body = try req.jsonBody()
        let id = body["automaticUserID"]?.string
        let settings = try await service.store.update { directory in
            guard id == nil || directory.user(id) != nil else {
                throw Abort(.badRequest, reason: "That person isn't in the directory")
            }
            directory.settings.automaticUserID = id
            return directory.settings
        }
        return try settings.response()
    }
}

/// There is no sign-in for the console, so at least keep other sites that are open in
/// the same browser from using it. Scripts send neither header.
struct SameOriginOnly: AsyncMiddleware {
    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        let site = request.headers.first(name: "Sec-Fetch-Site")
        guard site == nil || site == "same-origin" || site == "none" else {
            throw Abort(.forbidden, reason: "Another site can't use this API")
        }
        if site == nil, let origin = request.headers.first(name: .origin),
            URL(string: origin)?.host
                != request.headers.first(name: .host)?.split(separator: ":").first.map(String.init)
        {
            throw Abort(.forbidden, reason: "Another site can't use this API")
        }
        return try await next.respond(to: request)
    }
}

extension Encodable {
    func response(_ status: HTTPStatus = .ok) throws -> Response {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return Response(
            status: status, headers: ["Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store"],
            body: .init(data: try encoder.encode(self)))
    }
}
