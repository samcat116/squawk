import AsyncHTTPClient
import Foundation

/// Pushes the directory to applications over SCIM.
actor Provisioner {
    struct Outcome: Codable, Sendable {
        var changed = 0
        var problems: [String] = []
        /// The application doesn't answer or refuses the token, so the rest would fail too.
        var stopped = false

        enum CodingKeys: CodingKey { case changed, problems }
    }

    private let store: Store
    private let log: ActivityLog
    private let client: HTTPClient
    /// The last sync of each application. The next one starts after it, so two never
    /// create the same user twice.
    private var latest: [String: Task<Outcome, Never>] = [:]

    init(store: Store, log: ActivityLog, client: HTTPClient) {
        self.store = store
        self.log = log
        self.client = client
    }

    func sync(applicationID: String) async -> Outcome {
        let previous = latest[applicationID]
        let task = Task {
            _ = await previous?.value
            return await self.run(applicationID)
        }
        latest[applicationID] = task
        return await task.value
    }

    /// Called after every change to the directory. Doesn't wait for the applications.
    func directoryChanged() async {
        for application in await store.directory.applications
        where application.scim.automatic && !application.scim.baseURL.isEmpty {
            Task { await self.sync(applicationID: application.id) }
        }
    }

    /// Any request, for what a sync wouldn't send.
    func send(method: String, path: String, body: JSONValue?, to application: Application) async -> HTTPExchange {
        await exchange(method, path, body: body, application: application, title: "\(method.uppercased()) \(path)")
    }

    private func run(_ applicationID: String) async -> Outcome {
        var outcome = Outcome()
        guard let application = await store.directory.application(applicationID) else { return outcome }
        guard !application.scim.baseURL.isEmpty else {
            outcome.problems = ["\(application.name) has no SCIM address"]
            return outcome
        }
        // Groups name their members by the application's IDs, so users go first.
        // A group that lost its people is changed before they are deleted.
        let users = SCIMResources.userChanges(for: application, in: await store.directory)
        await apply(users.filter { !$0.change.isDelete }, "Users", \.users, application, &outcome)
        let groups = SCIMResources.groupChanges(for: application, in: await store.directory)
        await apply(groups, "Groups", \.groups, application, &outcome)
        await apply(users.filter(\.change.isDelete), "Users", \.users, application, &outcome)
        return outcome
    }

    private func apply(
        _ changes: [(id: String, change: SCIMResources.Change)], _ endpoint: String,
        _ links: WritableKeyPath<SCIMLinks, [String: SCIMLink]> & Sendable, _ application: Application,
        _ outcome: inout Outcome
    ) async {
        for (id, change) in changes where !outcome.stopped {
            let result: Step
            switch change {
            case .create(let resource):
                result = await create(resource, endpoint, application)
            case .update(let link, let resource):
                result = await update(link, to: resource, endpoint, application)
            case .delete(let link):
                // Somebody else's now, for example after a user was made again
                // under the same name.
                let current = await store.directory.scimLinks[application.id]?[keyPath: links] ?? [:]
                if current.contains(where: { $0.key != id && $0.value.remoteID == link.remoteID }) {
                    result = Step()
                } else {
                    result = await delete(link, endpoint, application)
                }
            }
            do {
                try await store.update { directory in
                    guard directory.application(application.id) != nil else { return }
                    directory.scimLinks[application.id, default: SCIMLinks()][keyPath: links][id] = result.link
                }
            } catch {
                outcome.problems.append("Could not save the directory: \(error)")
                return
            }
            outcome.stopped = result.stop
            if let problem = result.problem {
                outcome.problems.append(problem)
            } else {
                outcome.changed += 1
            }
        }
    }

    /// The link to keep, and what went wrong.
    private struct Step {
        var link: SCIMLink?
        var problem: String?
        var stop = false

        init(_ link: SCIMLink? = nil, problem: String? = nil) {
            self.link = link
            self.problem = problem
        }

        init(_ link: SCIMLink?, failed answer: HTTPExchange, _ name: String) {
            self.link = link
            problem = "\(name): \(answer.problem ?? "failed")"
            stop = answer.status == nil || answer.status == 401
        }
    }

    private func create(
        _ resource: JSONValue, _ endpoint: String, _ application: Application
    ) async -> Step {
        let name = Self.name(of: resource)
        if let missing = Self.missingMember(resource, name) { return Step(problem: missing) }
        let answer = await exchange(
            "POST", endpoint, body: resource, application: application, title: "Create \(name)")
        if answer.succeeded {
            guard let id = answer.body?["id"]?.string else { return Step(problem: "\(name): the answer has no id") }
            return Step(SCIMLink(remoteID: id, sent: resource))
        }
        guard answer.status == 409 else { return Step(nil, failed: answer, name) }

        // It is there already, so take it over like a real provider does.
        let attribute = endpoint == "Users" ? "userName" : "displayName"
        let filter = "\(attribute) eq \(JSONValue.string(name).encodedText)"
        let query = filter.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        let search = await exchange(
            "GET", "\(endpoint)?filter=\(query)", body: nil, application: application, title: "Find \(name)")
        guard let id = search.body?["Resources"]?.array?.first?["id"]?.string else {
            return Step(nil, failed: answer, name)
        }
        let link = SCIMLink(remoteID: id, sent: [:])
        var step = await update(link, to: resource, endpoint, application, replacing: true)
        if let problem = step.problem {
            step.problem = "\(problem). \(name) exists there already, and the application won't let it be taken over."
        }
        return step
    }

    private func update(
        _ link: SCIMLink, to resource: JSONValue, _ endpoint: String, _ application: Application,
        replacing: Bool = false
    ) async -> Step {
        let name = Self.name(of: resource)
        if let missing = Self.missingMember(resource, name) { return Step(link, problem: missing) }
        let path = "\(endpoint)/\(link.remoteID)"
        let answer: HTTPExchange
        if application.scim.updateMethod == .put || replacing {
            let body = JSONValue.object((resource.object ?? [:]).overlaid(with: ["id": .string(link.remoteID)]))
            answer = await exchange("PUT", path, body: body, application: application, title: "Replace \(name)")
        } else {
            answer = await exchange(
                "PATCH", path, body: SCIMResources.patch(from: link.sent, to: resource), application: application,
                title: "Update \(name)")
        }
        if answer.succeeded { return Step(SCIMLink(remoteID: link.remoteID, sent: resource)) }
        // Gone over there. The next sync creates it again.
        if answer.status == 404, !replacing {
            return Step(problem: "\(name): the application no longer has it. Sync again to create it.")
        }
        return Step(replacing ? nil : link, failed: answer, name)
    }

    private func delete(
        _ link: SCIMLink, _ endpoint: String, _ application: Application
    ) async -> Step {
        let name = Self.name(of: link.sent)
        let answer = await exchange(
            "DELETE", "\(endpoint)/\(link.remoteID)", body: nil, application: application, title: "Delete \(name)")
        if answer.succeeded || answer.status == 404 { return Step() }
        return Step(link, failed: answer, name)
    }

    private func exchange(
        _ method: String, _ path: String, body: JSONValue?, application: Application, title: String
    ) async -> HTTPExchange {
        let base = application.scim.baseURL.trimmingSuffix("/")
        let url = base + "/" + path.drop { $0 == "/" }
        var headers = [("Accept", "application/scim+json")]
        if !application.scim.token.isEmpty { headers.append(("Authorization", "Bearer \(application.scim.token)")) }
        if body != nil { headers.append(("Content-Type", "application/scim+json")) }
        let answer = await HTTPExchange.send(method, url, headers: headers, body: body?.encoded(), using: client)
        await log.add(
            Activity(
                kind: .scim, title: title, ok: answer.succeeded, application: application.name,
                request: "\(method.uppercased()) \(url)", status: answer.status, sent: body, received: answer.body,
                note: answer.failure))
        return answer
    }

    private static func name(of resource: JSONValue) -> String {
        resource["userName"]?.string ?? resource["displayName"]?.string ?? "resource"
    }

    /// A member that couldn't be created keeps its group back, rather than sending the
    /// group without it and calling that a success.
    private static func missingMember(_ resource: JSONValue, _ name: String) -> String? {
        let members = resource["members"]?.array ?? []
        guard members.contains(where: { $0["value"]?.string?.hasPrefix("missing:") == true }) else { return nil }
        return "\(name): not sent, because some of its members could not be created"
    }
}

extension SCIMResources.Change {
    var isDelete: Bool { if case .delete = self { true } else { false } }
}

extension JSONValue {
    var encodedText: String { String(decoding: encoded(), as: UTF8.self) }
}

extension String {
    func trimmingSuffix(_ suffix: Character) -> String {
        var text = self
        while text.last == suffix { text.removeLast() }
        return text
    }
}
