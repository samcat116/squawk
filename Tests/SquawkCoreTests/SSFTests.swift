import AsyncHTTPClient
import Foundation
import NIOConcurrencyHelpers
import SwiftSSF
import Testing

@testable import SquawkCore

/// Remembers what the receiver accepted and refused.
final class Inbox: SSFEventHandler {
    let events = NIOLockedValueBox<[SecurityEventToken]>([])
    let errors = NIOLockedValueBox(0)
    func handleEvent(_ token: SecurityEventToken) { events.withLockedValue { $0.append(token) } }
    func handleError(_ error: SSFError, token: SecurityEventToken?) { errors.withLockedValue { $0 += 1 } }

    var types: [String] { events.withLockedValue { $0.flatMap(\.payload.eventTypes) } }
}

@Suite struct SSFTests {
    static let signal: [String: JSON] = [
        "type": .string(CAEPEventTypes.sessionRevoked), "subject": ["format": "email", "email": "alice@example.com"],
    ]

    /// The result of each stream, such as "delivered".
    @discardableResult
    static func send(_ lab: Lab, _ extra: [String: JSON] = [:]) async throws -> [String] {
        let answer = try await lab.api("POST", "signals", .object(signal.merging(extra) { $1 }))
        #expect(answer.status == 200, "\(answer.text)")
        return (answer.json.array ?? []).compactMap { $0["result"]?.string }
    }

    static func withReceiver(_ lab: Lab, _ body: (SSFReceiver) async throws -> Void) async throws {
        let app = try await lab.createApplication(["name": "App", "clientID": "app"])
        let client = HTTPClient()
        let receiver = SSFReceiver(
            configuration: .init(
                transmitterURL: URL(string: lab.url)!, authToken: app.ssfToken,
                expectedAudience: [app.audience], httpClient: client, logLevel: .critical))
        do {
            try await body(receiver)
        } catch {
            try? await receiver.shutdown()
            try? await client.shutdown()
            throw error
        }
        try await receiver.shutdown()
        try await client.shutdown()
    }

    @Test func aPollingApplicationGetsSignals() async throws {
        try await Lab.run { lab in
            try await Self.withReceiver(lab) { receiver in
                let stream = try await receiver.createStream(
                    eventsRequested: [CAEPEventTypes.sessionRevoked, "https://unknown.example/event"],
                    description: "Test")
                #expect(stream.events_delivered == [CAEPEventTypes.sessionRevoked])
                #expect(stream.iss.absoluteString == lab.url)
                #expect(try await receiver.listStreams().count == 1)

                #expect(try await Self.send(lab, ["payload": ["reason_admin": ["en": "Test"]]]) == ["queued"])
                // One it didn't ask for.
                #expect(try await Self.send(lab, ["type": .string(CAEPEventTypes.credentialChange)]) == ["skipped"])

                let inbox = Inbox()
                let result = try await receiver.pollEvents(stream: stream, handler: inbox)
                #expect(result.processed == 1)
                #expect(inbox.types == [CAEPEventTypes.sessionRevoked])
                let token = inbox.events.withLockedValue { $0.first }
                #expect(token?.payload.sub_id?.string("email") == "alice@example.com")
                // Acknowledged, so it doesn't come again.
                #expect(try await receiver.pollEvents(stream: stream, handler: inbox).processed == 0)

                try await receiver.deleteStream(id: stream.stream_id)
                #expect(try await receiver.listStreams().isEmpty)
            }
        }
    }

    @Test func aLongPollAnswersAsSoonAsThereIsSomething() async throws {
        try await Lab.run { lab in
            try await Self.withReceiver(lab) { receiver in
                let stream = try await receiver.createStream(eventsRequested: [CAEPEventTypes.sessionRevoked])
                let inbox = Inbox()
                let start = ContinuousClock.now
                async let poll = receiver.pollEvents(
                    stream: stream, returnImmediately: false, timeout: .seconds(40), handler: inbox)
                try await Task.sleep(for: .milliseconds(300))
                try await Self.send(lab)
                #expect(try await poll.processed == 1)
                #expect(ContinuousClock.now - start < .seconds(15))
            }
        }
    }

    @Test func aPushStreamDelivers() async throws {
        try await Lab.run { lab in
            try await Self.withReceiver(lab) { receiver in
                let port = try await Lab.freePort()
                let inbox = Inbox()
                let server = try await receiver.startPushServer(
                    configuration: .init(port: port, host: "127.0.0.1", expectedAuthHeader: "Bearer push"),
                    eventHandler: inbox)
                let stream = try await receiver.createStream(
                    eventsRequested: [CAEPEventTypes.sessionRevoked],
                    delivery: .init(
                        method: .push, endpoint_url: URL(string: "http://127.0.0.1:\(port)/ssf/events"),
                        authorization_header: "Bearer push"))
                try await receiver.verifyStreamAndAwaitEvent(id: stream.stream_id, timeout: .seconds(10))

                #expect(try await Self.send(lab) == ["delivered"])
                #expect(inbox.types.last == CAEPEventTypes.sessionRevoked)

                // The receiver must refuse every fault, and we must say that it did.
                for fault in TokenFault.allCases where ![.expired, .wrongNonce].contains(fault) {
                    let accepted = inbox.types.count
                    #expect(try await Self.send(lab, ["fault": .string(fault.rawValue)]) == ["failed"], "\(fault)")
                    #expect(inbox.types.count == accepted, "\(fault)")
                }

                // Paused: held back, then sent.
                try await receiver.setStreamStatus(id: stream.stream_id, status: .paused)
                let before = inbox.types.count
                #expect(try await Self.send(lab) == ["queued"])
                #expect(inbox.types.count == before)
                try await receiver.setStreamStatus(id: stream.stream_id, status: .enabled)
                #expect(try await eventually { inbox.types.last == CAEPEventTypes.sessionRevoked })
                #expect(try await eventually { inbox.types.count > before })
                #expect(await lab.service.store.directory.streams.first?.pending.isEmpty == true)

                try await server.shutdown()
                #expect(try await Self.send(lab) == ["failed"])
            }
        }
    }

    @Test func aStatusChangeFromHereIsAnnounced() async throws {
        try await Lab.run { lab in
            try await Self.withReceiver(lab) { receiver in
                let stream = try await receiver.createStream(eventsRequested: [CAEPEventTypes.sessionRevoked])
                try await lab.api("PUT", "streams/\(stream.stream_id)", ["status": "paused", "reason": "Maintenance"])
                let status = try await receiver.getStreamStatus(id: stream.stream_id)
                #expect(status.status == .paused)
                #expect(status.reason == "Maintenance")
                try await lab.api("PUT", "streams/\(stream.stream_id)", ["status": "enabled"])
                let inbox = Inbox()
                _ = try await receiver.pollEvents(stream: stream, handler: inbox)
                #expect(inbox.types == [SSFEventTypes.streamUpdated, SSFEventTypes.streamUpdated])
            }
        }
    }

    @Test func aRemovedSubjectIsLeftOutUnlessForced() async throws {
        try await Lab.run { lab in
            try await Self.withReceiver(lab) { receiver in
                let stream = try await receiver.createStream(eventsRequested: [CAEPEventTypes.sessionRevoked])
                let subject = SubjectIdentifier(format: "email", members: ["email": "alice@example.com"])
                try await receiver.removeSubject(streamId: stream.stream_id, subject: subject)
                #expect(try await Self.send(lab) == ["skipped"])
                #expect(try await Self.send(lab, ["force": true]) == ["queued"])
                try await receiver.addSubject(streamId: stream.stream_id, subject: subject)
                #expect(try await Self.send(lab) == ["queued"])
            }
        }
    }

    @Test func sendingAgainRepeatsTheSameToken() async throws {
        try await Lab.run { lab in
            try await Self.withReceiver(lab) { receiver in
                _ = try await receiver.createStream(eventsRequested: [CAEPEventTypes.sessionRevoked])
                try await Self.send(lab)
                let activity = try await lab.api("GET", "activity").json
                let entry = (activity.array ?? []).first {
                    $0["token"] != nil
                }
                let resent = try await lab.api(
                    "POST", "signals/resend", ["activityID": try #require(entry?["id"])])
                #expect(resent.status == 200, "\(resent.text)")
                let tokens = await lab.service.store.directory.streams.first?.pending.map(\.token) ?? []
                #expect(tokens.count == 2)
                #expect(Set(tokens).count == 1)
            }
        }
    }

    @Test func managingStreamsNeedsTheToken() async throws {
        try await Lab.run { lab in
            let app = try await lab.createApplication(["name": "App", "clientID": "app", "clientSecret": "secret"])
            let configuration = try await lab.send("GET", "/.well-known/ssf-configuration").json
            let endpoint = try #require(configuration["configuration_endpoint"]?.string)
            #expect(try await lab.send("GET", endpoint).status == 401)
            let wrong = try await lab.send("GET", endpoint, headers: ["Authorization": "Bearer nope"])
            #expect(wrong.status == 401)
            let fixed = try await lab.send(
                "GET", endpoint, headers: ["Authorization": "Bearer \(app.ssfToken)"])
            #expect(fixed.status == 200)

            // Or a token from the OAuth client credentials grant.
            let answer = try await lab.post(
                form: [
                    "grant_type": "client_credentials", "client_id": "app", "client_secret": "secret",
                    "scope": "ssf.manage",
                ], to: "/token")
            let token = answer.json["access_token"]?.string ?? ""
            let granted = try await lab.send("GET", endpoint, headers: ["Authorization": "Bearer \(token)"])
            #expect(granted.status == 200)
        }
    }
}
