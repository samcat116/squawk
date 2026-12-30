import Foundation
import Vapor

/// The transmitter side of the Shared Signals Framework 1.0: discovery, stream
/// management, and polling (RFC 8936).
struct SSFRoutes: RouteCollection {
    let service: Service

    func boot(routes: any RoutesBuilder) throws {
        routes.get(".well-known", "ssf-configuration", use: configuration)
        let ssf = routes.grouped("ssf")
        ssf.post("streams", use: createStream)
        ssf.get("streams", use: readStreams)
        ssf.patch("streams") { try await updateStream($0, replacing: false) }
        ssf.put("streams") { try await updateStream($0, replacing: true) }
        ssf.delete("streams", use: deleteStream)
        ssf.get("status", use: readStatus)
        ssf.post("status", use: updateStatus)
        ssf.post("subjects", "add", use: addSubject)
        ssf.post("subjects", "remove", use: removeSubject)
        ssf.post("verify", use: verify)
        ssf.post("poll", ":streamID", use: poll)
    }

    func configuration(_ req: Request) async throws -> Response {
        let issuer = service.issuer
        return .json([
            "spec_version": "1_0",
            "issuer": .string(issuer),
            "jwks_uri": .string("\(issuer)/jwks"),
            "delivery_methods_supported": ["urn:ietf:rfc:8935", "urn:ietf:rfc:8936"],
            "configuration_endpoint": .string("\(issuer)/ssf/streams"),
            "status_endpoint": .string("\(issuer)/ssf/status"),
            "add_subject_endpoint": .string("\(issuer)/ssf/subjects/add"),
            "remove_subject_endpoint": .string("\(issuer)/ssf/subjects/remove"),
            "verification_endpoint": .string("\(issuer)/ssf/verify"),
            "authorization_schemes": [["spec_urn": "urn:ietf:rfc:6749"], ["spec_urn": "urn:ietf:rfc:6750"]],
            "default_subjects": "ALL",
        ])
    }

    // MARK: - Streams

    func createStream(_ req: Request) async throws -> Response {
        let application = try await receiver(req)
        let body = try req.jsonBody()
        var stream = SSFStream(applicationID: application.id)
        try apply(body, to: &stream, replacing: true)
        let created = stream
        try await service.store.update { $0.streams.append(created) }
        await note("Stream created", application, sent: body, received: describe(created, application))
        return .json(describe(created, application), status: .created)
    }

    func readStreams(_ req: Request) async throws -> Response {
        let application = try await receiver(req)
        if req.query[String.self, at: "stream_id"] != nil {
            let stream = try await stream(req.query["stream_id"], of: application)
            return .json(describe(stream, application))
        }
        let streams = await service.store.directory.streams.filter { $0.applicationID == application.id }
        return .json(.array(streams.map { describe($0, application) }))
    }

    func updateStream(_ req: Request, replacing: Bool) async throws -> Response {
        let application = try await receiver(req)
        let body = try req.jsonBody()
        var stream = try await stream(body["stream_id"]?.string, of: application)
        let before = describe(stream, application)
        for name in ["iss", "aud", "events_supported", "events_delivered"] {
            if let given = body[name], given != before[name] {
                throw Abort(.badRequest, reason: "\(name) is set by the transmitter and doesn't match")
            }
        }
        try apply(body, to: &stream, replacing: replacing)
        let updated = stream
        try await service.store.update { directory in
            guard let index = directory.streams.firstIndex(where: { $0.id == updated.id }) else { return }
            directory.streams[index].pushURL = updated.pushURL
            directory.streams[index].pushAuthorization = updated.pushAuthorization
            directory.streams[index].eventsRequested = updated.eventsRequested
            directory.streams[index].description = updated.description
        }
        await note("Stream changed", application, sent: body, received: describe(updated, application))
        return .json(describe(updated, application))
    }

    func deleteStream(_ req: Request) async throws -> HTTPStatus {
        let application = try await receiver(req)
        let stream = try await stream(req.query["stream_id"], of: application)
        try await service.store.update { $0.streams.removeAll { $0.id == stream.id } }
        await note("Stream deleted", application, sent: ["stream_id": .string(stream.id)])
        return .noContent
    }

    /// Takes over what the receiver supplies.
    private func apply(_ body: JSONValue, to stream: inout SSFStream, replacing: Bool) throws {
        if let events = body["events_requested"]?.array {
            stream.eventsRequested = events.compactMap(\.string)
        } else if replacing {
            stream.eventsRequested = nil
        }
        if let description = body["description"]?.string {
            stream.description = description
        } else if replacing {
            stream.description = nil
        }
        guard let delivery = body["delivery"] else {
            if replacing { (stream.pushURL, stream.pushAuthorization) = (nil, nil) }
            return
        }
        switch delivery["method"]?.string {
        case "urn:ietf:rfc:8936", nil:
            (stream.pushURL, stream.pushAuthorization) = (nil, nil)
        case "urn:ietf:rfc:8935":
            guard let url = delivery["endpoint_url"]?.string, URL(string: url)?.host != nil else {
                throw Abort(.badRequest, reason: "Push delivery needs an endpoint_url")
            }
            stream.pushURL = url
            stream.pushAuthorization = delivery["authorization_header"]?.string
        case .some(let method):
            throw Abort(.badRequest, reason: "Unknown delivery method \(method)")
        }
    }

    private func describe(_ stream: SSFStream, _ application: Application) -> JSONValue {
        func list(_ values: [String]) -> JSONValue { .array(values.map { .string($0) }) }
        var delivery: [String: JSONValue]
        if let url = stream.pushURL {
            delivery = ["method": "urn:ietf:rfc:8935", "endpoint_url": .string(url)]
        } else {
            delivery = [
                "method": "urn:ietf:rfc:8936",
                "endpoint_url": .string("\(service.issuer)/ssf/poll/\(stream.id)"),
            ]
        }
        var result: [String: JSONValue] = [
            "stream_id": .string(stream.id),
            "iss": .string(service.issuer),
            "aud": .string(application.audience),
            "events_supported": list(EventCatalog.types),
            "events_delivered": list(stream.eventsDelivered),
            "delivery": .object(delivery),
        ]
        if let requested = stream.eventsRequested { result["events_requested"] = list(requested) }
        if let description = stream.description { result["description"] = .string(description) }
        return .object(result)
    }

    // MARK: - Status, subjects, verification

    func readStatus(_ req: Request) async throws -> Response {
        let application = try await receiver(req)
        return .json(status(of: try await stream(req.query["stream_id"], of: application)))
    }

    func updateStatus(_ req: Request) async throws -> Response {
        let application = try await receiver(req)
        let body = try req.jsonBody()
        let stream = try await stream(body["stream_id"]?.string, of: application)
        guard let status = body["status"]?.string.flatMap(SSFStream.Status.init(rawValue:)) else {
            throw Abort(.badRequest, reason: "status must be enabled, paused or disabled")
        }
        try await service.transmitter.changeStatus(status, reason: body["reason"]?.string, of: stream.id)
        if status == .enabled { afterwards(req) { try await service.transmitter.flush(stream.id) } }
        await note("Application set the stream to \(status.rawValue)", application, sent: body)
        return .json(self.status(of: try await self.stream(stream.id, of: application)))
    }

    private func status(of stream: SSFStream) -> JSONValue {
        var result: [String: JSONValue] = [
            "stream_id": .string(stream.id), "status": .string(stream.status.rawValue),
        ]
        if let reason = stream.statusReason { result["reason"] = .string(reason) }
        return .object(result)
    }

    func addSubject(_ req: Request) async throws -> HTTPStatus {
        try await changeSubject(req, title: "Subject added") { stream, subject in
            stream.removedSubjects.removeAll { $0 == subject }
        }
        return .ok
    }

    func removeSubject(_ req: Request) async throws -> HTTPStatus {
        try await changeSubject(req, title: "Subject removed") { stream, subject in
            if !stream.removedSubjects.contains(subject) { stream.removedSubjects.append(subject) }
        }
        return .noContent
    }

    private func changeSubject(
        _ req: Request, title: String, _ change: @escaping @Sendable (inout SSFStream, JSONValue) -> Void
    ) async throws {
        let application = try await receiver(req)
        let body = try req.jsonBody()
        let stream = try await stream(body["stream_id"]?.string, of: application)
        guard let subject = body["subject"], subject["format"]?.string != nil else {
            throw Abort(.badRequest, reason: "subject needs a format")
        }
        try await service.store.update { directory in
            guard let index = directory.streams.firstIndex(where: { $0.id == stream.id }) else { return }
            change(&directory.streams[index], subject)
        }
        await note(title, application, sent: body)
    }

    func verify(_ req: Request) async throws -> HTTPStatus {
        let application = try await receiver(req)
        let body = try req.jsonBody()
        let stream = try await stream(body["stream_id"]?.string, of: application)
        await note("Application asked for a verification event", application, sent: body)
        let payload: [String: JSONValue] = body["state"].map { ["state": $0] } ?? [:]
        // After the answer, since the application may hold a lock until it has it.
        afterwards(req) {
            _ = try await service.transmitter.sendAboutStream(EventCatalog.verification, payload: payload, to: stream)
        }
        return .noContent
    }

    // MARK: - Poll delivery

    func poll(_ req: Request) async throws -> Response {
        let application = try await receiver(req)
        let streamID = try await stream(req.parameters.get("streamID"), of: application).id
        let body = try req.jsonBody()
        let errors = body["setErrs"]?.object ?? [:]
        let done = Set((body["ack"]?.array ?? []).compactMap(\.string)).union(errors.keys)
        if !done.isEmpty {
            try await service.store.update { directory in
                guard let index = directory.streams.firstIndex(where: { $0.id == streamID }) else { return }
                directory.streams[index].pending.removeAll { done.contains($0.jti) }
            }
            await service.log.add(
                Activity(
                    kind: .ssf,
                    title: errors.isEmpty ? "\(done.count) polled events accepted" : "Polled events refused",
                    ok: errors.isEmpty, application: application.name, received: body))
        }

        let limit = body["maxEvents"]?.int ?? 100
        let deadline = Date().addingTimeInterval(body["returnImmediately"]?.bool == true ? 0 : 25)
        while true {
            let stream = try await stream(streamID, of: application)
            let ready = stream.status == .enabled ? stream.pending : []
            if limit <= 0 || !ready.isEmpty || Date() >= deadline {
                let batch = ready.prefix(max(0, limit))
                return .json([
                    "sets": .object(
                        Dictionary(batch.map { ($0.jti, .string($0.token)) }, uniquingKeysWith: { _, last in last })),
                    "moreAvailable": .bool(ready.count > batch.count),
                ])
            }
            try await Task.sleep(for: .milliseconds(300))
        }
    }

    // MARK: - Who is asking

    /// The application behind a bearer token: its own fixed one, or an access token
    /// from the client credentials grant.
    private func receiver(_ req: Request) async throws -> Application {
        guard let token = req.headers.bearerAuthorization?.token else {
            throw Abort(.unauthorized, headers: ["WWW-Authenticate": "Bearer"], reason: "A bearer token is missing")
        }
        let directory = await service.store.directory
        if let application = directory.applications.first(where: { $0.ssfToken == token }) { return application }
        if let claims = await service.store.keys.verifiedClaims(of: token), claims["token_use"]?.string == "client",
            (claims["exp"]?.int ?? 0) > Int(Date().timeIntervalSince1970),
            let application = directory.application(clientID: claims["client_id"]?.string)
        {
            let reading = req.method == .GET
            let scopes = (claims["scope"]?.string ?? "").split(separator: " ")
            guard scopes.contains("ssf.manage") || (reading && scopes.contains("ssf.read")) else {
                throw Abort(
                    .forbidden, headers: ["WWW-Authenticate": "Bearer error=\"insufficient_scope\""],
                    reason: "The access token needs the scope ssf.manage")
            }
            return application
        }
        await service.log.add(
            Activity(
                kind: .ssf, title: "Unknown SSF token", ok: false, request: "\(req.method) \(req.url.path)", status: 401
            ))
        throw Abort(
            .unauthorized, headers: ["WWW-Authenticate": "Bearer error=\"invalid_token\""],
            reason: "No application has this SSF token")
    }

    private func stream(_ id: String?, of application: Application) async throws -> SSFStream {
        guard let id else { throw Abort(.badRequest, reason: "stream_id is missing") }
        let streams = await service.store.directory.streams
        guard let stream = streams.first(where: { $0.id == id && $0.applicationID == application.id }) else {
            throw Abort(.notFound, reason: "This application has no stream \(id)")
        }
        return stream
    }

    private func afterwards(_ req: Request, _ work: @escaping @Sendable () async throws -> Void) {
        let logger = req.logger
        Task {
            do { try await work() } catch { logger.report(error: error) }
        }
    }

    private func note(
        _ title: String, _ application: Application, sent: JSONValue? = nil, received: JSONValue? = nil
    ) async {
        await service.log.add(
            Activity(
                kind: .ssf, title: title, ok: true, application: application.name,
                // The push secret belongs to the application.
                sent: received, received: sent.map(Self.withoutSecret)))
    }

    private static func withoutSecret(_ body: JSONValue) -> JSONValue {
        guard var object = body.object, var delivery = object["delivery"]?.object,
            delivery["authorization_header"] != nil
        else { return body }
        delivery["authorization_header"] = "(hidden)"
        object["delivery"] = .object(delivery)
        return .object(object)
    }
}
