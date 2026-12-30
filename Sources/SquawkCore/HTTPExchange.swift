import AsyncHTTPClient
import Foundation
import NIOCore
import NIOFoundationCompat
import Vapor

/// One request to an application under test, and whatever came back.
struct HTTPExchange: Sendable {
    var status: Int?
    var body: JSONValue?
    /// Why there is no answer, such as a refused connection.
    var failure: String?

    var succeeded: Bool { status.map { (200..<300).contains($0) } ?? false }

    /// The reason to show: the `detail` of a SCIM error, the `description` of an SSF one.
    var problem: String? {
        guard !succeeded else { return nil }
        if let failure { return failure }
        let text = ["detail", "description", "err", "error_description", "reason", "message"]
            .lazy.compactMap { self.body?[$0]?.string }.first
        return "HTTP \(status ?? 0)" + (text.map { ": \($0)" } ?? "")
    }

    static func send(
        _ method: String, _ url: String, headers: [(String, String)], body: Data?, using client: HTTPClient
    ) async -> HTTPExchange {
        var request = HTTPClientRequest(url: url)
        request.method = HTTPMethod(rawValue: method.uppercased())
        request.headers.add(name: "User-Agent", value: "squawk")
        for (name, value) in headers { request.headers.add(name: name, value: value) }
        if let body { request.body = .bytes(ByteBuffer(data: body)) }
        do {
            let response = try await client.execute(request, timeout: .seconds(20))
            let data = Data(buffer: try await response.body.collect(upTo: 4 << 20))
            var json: JSONValue?
            if !data.isEmpty {
                json = (try? JSONValue(parsing: data)) ?? .string(String(decoding: data.prefix(4000), as: UTF8.self))
            }
            return HTTPExchange(status: Int(response.status.code), body: json)
        } catch {
            return HTTPExchange(failure: "No answer from \(url): \(error)")
        }
    }
}
