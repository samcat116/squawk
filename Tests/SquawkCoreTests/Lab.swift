import AsyncHTTPClient
import Foundation
import NIOCore
import NIOPosix
import Vapor

@testable import SquawkCore

typealias JSON = SquawkCore.JSONValue

/// A Squawk on a port of its own, and a client that follows no redirects.
struct Lab: Sendable {
    let url: String
    let service: Service
    let client: HTTPClient

    static func run(dataFile: URL? = nil, _ body: (Lab) async throws -> Void) async throws {
        var options = ServerOptions()
        options.port = try await freePort()
        options.publicURL = "http://127.0.0.1:\(options.port)"
        options.dataFile = dataFile
        let app = try await Vapor.Application.make(.init(name: "testing", arguments: ["squawk"]))
        app.logger.logLevel = .error
        let client = HTTPClient(configuration: .init(redirectConfiguration: .disallow))
        do {
            let service = try SquawkServer.configure(app, options: options)
            try await app.startup()
            try await body(Lab(url: options.issuer, service: service, client: client))
        } catch {
            try? await client.shutdown()
            try? await app.asyncShutdown()
            throw error
        }
        try await client.shutdown()
        try await app.asyncShutdown()
    }

    static func freePort() async throws -> Int {
        let channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .bind(host: "127.0.0.1", port: 0).get()
        let port = channel.localAddress?.port ?? 0
        try await channel.close()
        return port
    }

    struct Answer {
        var status: Int
        var headers: HTTPHeaders
        var text: String
        var json: JSON { (try? JSON(parsing: Data(text.utf8))) ?? .null }

        /// The query of the redirect.
        var redirect: [String: String] {
            let items = headers.first(name: "Location").flatMap(URLComponents.init(string:))?.queryItems ?? []
            return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
        }
    }

    func send(
        _ method: String, _ path: String, headers: [String: String] = [:], body: String? = nil
    ) async throws -> Answer {
        var request = HTTPClientRequest(url: path.hasPrefix("http") ? path : url + path)
        request.method = .init(rawValue: method)
        for (name, value) in headers { request.headers.add(name: name, value: value) }
        if let body { request.body = .bytes(ByteBuffer(string: body)) }
        let response = try await client.execute(request, timeout: .seconds(40))
        let text = String(buffer: try await response.body.collect(upTo: 1 << 22))
        return Answer(status: Int(response.status.code), headers: response.headers, text: text)
    }

    func post(form: [String: String], to path: String, headers: [String: String] = [:]) async throws -> Answer {
        let body = form.map { "\(Self.escape($0.key))=\(Self.escape($0.value))" }.joined(separator: "&")
        return try await send(
            "POST", path,
            headers: headers.merging(["Content-Type": "application/x-www-form-urlencoded"]) { $1 }, body: body)
    }

    @discardableResult
    func api(_ method: String, _ path: String, _ body: JSON? = nil) async throws -> Answer {
        try await send(
            method, "/api/\(path)", headers: ["Content-Type": "application/json"], body: body?.encodedText)
    }

    func createApplication(_ fields: JSON) async throws -> SquawkCore.Application {
        let answer = try await api("POST", "applications", fields)
        guard answer.status == 201 else { throw Abort(.internalServerError, reason: answer.text) }
        return try JSONDecoder().decode(SquawkCore.Application.self, from: Data(answer.text.utf8))
    }

    static func escape(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? text
    }
}

func eventually(_ condition: () async throws -> Bool) async throws -> Bool {
    for _ in 0..<100 {
        if try await condition() { return true }
        try await Task.sleep(for: .milliseconds(50))
    }
    return false
}

/// The sample people have fixed IDs.
let alice = "00000000-0000-4000-8000-000000000001"
let bob = "00000000-0000-4000-8000-000000000002"
let engineering = "00000000-0000-4000-9000-000000000002"
