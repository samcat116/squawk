import AsyncHTTPClient
import Foundation

/// Signs security event tokens and gets them to the receivers.
actor Transmitter {
    struct Signal: Sendable {
        var type: String
        var subject: JSONValue
        var payload: [String: JSONValue]
        var fault: TokenFault?
        /// Send it even if the stream didn't ask for this event or left out this subject.
        var force = false
    }

    struct Delivery: Codable, Sendable {
        enum Result: String, Codable, Sendable { case delivered, queued, skipped, failed }
        var streamID: String
        var application: String
        var result: Result
        var detail: String?
    }

    private let store: Store
    private let log: ActivityLog
    private let client: HTTPClient
    private let issuer: String

    init(store: Store, log: ActivityLog, client: HTTPClient, issuer: String) {
        self.store = store
        self.log = log
        self.client = client
        self.issuer = issuer
    }

    func send(_ signal: Signal, to stream: SSFStream) async throws -> Delivery {
        let directory = await store.directory
        let name = directory.application(stream.applicationID)?.name ?? "Unknown application"
        func skipped(_ reason: String) -> Delivery {
            Delivery(streamID: stream.id, application: name, result: .skipped, detail: reason)
        }
        if !signal.force {
            if stream.status == .disabled { return skipped("The stream is disabled") }
            if !stream.eventsDelivered.contains(signal.type) {
                return skipped("The stream didn't ask for this event")
            }
            if stream.removedSubjects.contains(signal.subject) {
                return skipped("The application removed this subject from the stream")
            }
        }
        let title = EventCatalog.kinds.first { $0.type == signal.type }?.title ?? signal.type
        let event = SSFStream.PendingEvent(
            jti: Identifier.make(), token: "", summary: title)
        return try await transmit(event, signal, over: stream, application: name)
    }

    /// Verification and stream-updated events are about the stream itself. They skip
    /// the checks above, as the spec allows.
    func sendAboutStream(_ type: String, payload: [String: JSONValue], to stream: SSFStream) async throws -> Delivery {
        let name = await store.directory.application(stream.applicationID)?.name ?? "Unknown application"
        let signal = Signal(
            type: type, subject: ["format": "opaque", "id": .string(stream.id)], payload: payload, force: true)
        let title = type == EventCatalog.verification ? "Verification" : "Stream updated"
        let event = SSFStream.PendingEvent(jti: Identifier.make(), token: "", summary: title)
        return try await transmit(event, signal, over: stream, application: name)
    }

    /// The same token again, to see that the application applies it once.
    func resend(_ token: String, summary: String, to stream: SSFStream) async throws -> Delivery {
        let name = await store.directory.application(stream.applicationID)?.name ?? "Unknown application"
        let jti = Self.claims(of: token)?["jti"]?.string ?? Identifier.make()
        return try await deliver(
            SSFStream.PendingEvent(jti: jti, token: token, summary: summary), over: stream, application: name)
    }

    private func transmit(
        _ event: SSFStream.PendingEvent, _ signal: Signal, over stream: SSFStream, application: String
    ) async throws -> Delivery {
        let audience = await store.directory.application(stream.applicationID)?.audience ?? stream.applicationID
        let now = Int(Date().timeIntervalSince1970)
        var claims: [String: JSONValue] = [
            "iss": .string(issuer),
            "jti": .string(event.jti),
            "iat": .int(now),
            "aud": .string(audience),
            "sub_id": signal.subject,
            "events": [signal.type: .object(signal.payload)],
        ]
        switch signal.fault {
        case .wrongIssuer: claims["iss"] = "https://somebody-else.example"
        case .wrongAudience: claims["aud"] = "somebody-else"
        // Security event tokens have no `exp`, so this one was issued long ago.
        case .expired: claims["iat"] = .int(now - 30 * 24 * 3600)
        default: break
        }
        var event = event
        event.token = try await store.keys.sign(.object(claims), type: "secevent+jwt", fault: signal.fault)
        return try await deliver(event, over: stream, application: application)
    }

    private func deliver(
        _ event: SSFStream.PendingEvent, over stream: SSFStream, application: String
    ) async throws -> Delivery {
        let current = await store.directory.streams.first { $0.id == stream.id } ?? stream
        guard current.pushURL != nil, current.status != .paused else {
            try await store.update { directory in
                guard let index = directory.streams.firstIndex(where: { $0.id == stream.id }) else { return }
                directory.streams[index].pending.append(event)
            }
            let reason = current.status == .paused ? "The stream is paused" : "Waiting for the application to poll"
            await log.add(
                Activity(
                    kind: .ssf, title: "\(event.summary) queued", ok: true, application: application,
                    sent: Self.claims(of: event.token), note: reason, token: event.token, streamID: stream.id))
            return Delivery(streamID: stream.id, application: application, result: .queued, detail: reason)
        }
        return await push(event, over: current, application: application)
    }

    /// RFC 8935. One attempt: a person is watching, and can send it again.
    private func push(
        _ event: SSFStream.PendingEvent, over stream: SSFStream, application: String
    ) async -> Delivery {
        let url = stream.pushURL ?? ""
        var headers = [("Content-Type", "application/secevent+jwt"), ("Accept", "application/json")]
        if let authorization = stream.pushAuthorization { headers.append(("Authorization", authorization)) }
        let answer = await HTTPExchange.send(
            "POST", url, headers: headers, body: Data(event.token.utf8), using: client)
        await log.add(
            Activity(
                kind: .ssf, title: event.summary, ok: answer.succeeded, application: application,
                request: "POST \(url)", status: answer.status, sent: Self.claims(of: event.token),
                received: answer.body, note: answer.failure, token: event.token, streamID: stream.id))
        return Delivery(
            streamID: stream.id, application: application, result: answer.succeeded ? .delivered : .failed,
            detail: answer.problem ?? answer.status.map { "HTTP \($0)" })
    }

    /// Changes the status, and tells the receiver in the order the spec wants: before
    /// the stream stops, and after it starts again.
    func setStatus(_ status: SSFStream.Status, reason: String?, of stream: SSFStream) async throws {
        var payload: [String: JSONValue] = ["status": .string(status.rawValue)]
        if let reason { payload["reason"] = .string(reason) }
        let stopping = stream.status == .enabled && status != .enabled
        if stopping {
            _ = try await sendAboutStream(EventCatalog.streamUpdated, payload: payload, to: stream)
        }
        try await changeStatus(status, reason: reason, of: stream.id)
        guard status == .enabled, stream.status != .enabled else { return }
        _ = try await sendAboutStream(EventCatalog.streamUpdated, payload: payload, to: stream)
        try await flush(stream.id)
    }

    /// Changes the status without a word, for a receiver that asked for it itself.
    func changeStatus(_ status: SSFStream.Status, reason: String?, of streamID: String) async throws {
        try await store.update { directory in
            guard let index = directory.streams.firstIndex(where: { $0.id == streamID }) else { return }
            directory.streams[index].status = status
            directory.streams[index].statusReason = reason
            // A disabled stream holds nothing back for later.
            if status == .disabled { directory.streams[index].pending = [] }
        }
    }

    /// Sends what a paused push stream held back.
    func flush(_ streamID: String) async throws {
        let held = try await store.update { directory -> [SSFStream.PendingEvent] in
            guard let index = directory.streams.firstIndex(where: { $0.id == streamID }),
                directory.streams[index].pushURL != nil
            else { return [] }
            defer { directory.streams[index].pending = [] }
            return directory.streams[index].pending
        }
        guard let stream = await store.directory.streams.first(where: { $0.id == streamID }) else { return }
        let name = await store.directory.application(stream.applicationID)?.name ?? "Unknown application"
        for event in held { _ = await push(event, over: stream, application: name) }
    }

    static func claims(of token: String) -> JSONValue? {
        let parts = token.split(separator: ".")
        guard parts.count == 3, let data = Data(base64URL: parts[1]) else { return nil }
        return try? JSONValue(parsing: data)
    }
}
