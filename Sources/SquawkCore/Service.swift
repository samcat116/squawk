import Foundation
import NIOSSL
import Vapor

/// What the routes share.
struct Service: Sendable {
    let issuer: String
    let store: Store
    let log: ActivityLog
    let provisioner: Provisioner
    let transmitter: Transmitter
    let codes = AuthorizationCodes()
    let restarts = SignInRestarts()

    init(issuer: String, store: Store, client: HTTPClient) {
        self.issuer = issuer
        self.store = store
        log = ActivityLog()
        provisioner = Provisioner(store: store, log: log, client: client)
        transmitter = Transmitter(store: store, log: log, client: client, issuer: issuer)
    }
}

/// Settings from the environment, all optional.
public struct ServerOptions: Sendable {
    public var host = "127.0.0.1"
    public var port = 9400
    /// The address that applications and browsers use, which is also the issuer.
    public var publicURL: String?
    /// Nil keeps nothing between restarts.
    public var dataFile: URL?
    public var certificateFile: String?
    public var keyFile: String?

    public init() {}

    public init(environment: [String: String]) throws {
        func value(_ name: String) -> String? {
            environment["SQUAWK_\(name)"].flatMap { $0.isEmpty ? nil : $0 }
        }
        host = value("HOST") ?? host
        if let text = value("PORT") {
            guard let number = Int(text), (1...65535).contains(number) else {
                throw OptionError(message: "SQUAWK_PORT must be a port number, not '\(text)'")
            }
            port = number
        }
        publicURL = value("URL")
        dataFile = URL(fileURLWithPath: value("DATA") ?? "data/squawk.json")
        certificateFile = value("TLS_CERT")
        keyFile = value("TLS_KEY")
        guard (certificateFile == nil) == (keyFile == nil) else {
            throw OptionError(message: "SQUAWK_TLS_CERT and SQUAWK_TLS_KEY go together")
        }
    }

    var issuer: String {
        publicURL?.trimmingSuffix("/") ?? "\(certificateFile == nil ? "http" : "https")://localhost:\(port)"
    }

    struct OptionError: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }
}

public enum SquawkServer {
    public static func run() async throws {
        let options = try ServerOptions(environment: ProcessInfo.processInfo.environment)
        var environment = try Environment.detect()
        try LoggingSystem.bootstrap(from: &environment)
        // Vapor would read its own command line here. This server has none.
        environment.commandInput.arguments = []
        let app = try await Vapor.Application.make(environment)
        do {
            try configure(app, options: options)
            app.logger.notice("Squawk is at \(options.issuer)")
            try await app.execute()
        } catch {
            app.logger.critical("\(error)")
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    @discardableResult
    static func configure(_ app: Vapor.Application, options: ServerOptions) throws -> Service {
        app.http.server.configuration.hostname = options.host
        app.http.server.configuration.port = options.port
        if let certificate = options.certificateFile, let key = options.keyFile {
            app.http.server.configuration.tlsConfiguration = .makeServerConfiguration(
                certificateChain: try NIOSSLCertificate.fromPEMFile(certificate).map { .certificate($0) },
                privateKey: .privateKey(try NIOSSLPrivateKey(file: key, format: .pem)))
        }
        // A person is waiting to hear that the address is wrong.
        app.http.client.configuration.timeout.connect = .seconds(5)
        // Following one would turn a POST into a GET, and hide the wrong address.
        app.http.client.configuration.redirectConfiguration = .disallow
        let store = try Store(file: options.dataFile, logger: app.logger)
        let service = Service(issuer: options.issuer, store: store, client: app.http.client.shared)
        app.middleware = Middlewares()
        app.middleware.use(ErrorResponses())
        try app.register(collection: OIDCRoutes(service: service))
        try app.register(collection: SSFRoutes(service: service))
        try app.register(collection: AdminRoutes(service: service))
        try app.register(collection: WebRoutes())
        return service
    }
}

/// Errors as JSON, with both of the names that OAuth and everybody else look for.
struct ErrorResponses: AsyncMiddleware {
    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        do {
            return try await next.respond(to: request)
        } catch {
            let abort = error as? any AbortError
            let status = abort?.status ?? .internalServerError
            if abort == nil { request.logger.report(error: error) }
            let reason = abort?.reason ?? "\(error)"
            let response = Response.json(
                ["error": .string(status.reasonPhrase), "description": .string(reason)], status: status)
            abort?.headers.forEach { response.headers.replaceOrAdd(name: $0.name, value: $0.value) }
            return response
        }
    }
}

extension Response {
    static func json(_ value: JSONValue, status: HTTPStatus = .ok) -> Response {
        Response(
            status: status,
            headers: ["Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store"],
            body: .init(data: value.encoded()))
    }

    static func html(_ text: String, status: HTTPStatus = .ok) -> Response {
        Response(
            status: status,
            headers: ["Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store"],
            body: .init(string: text))
    }
}

extension Request {
    /// The body as JSON, whatever content type came with it.
    func jsonBody() throws -> JSONValue {
        guard let buffer = body.data, let value = try? JSONValue(parsing: Data(buffer: buffer)), value.object != nil
        else { throw Abort(.badRequest, reason: "The body must be a JSON object") }
        return value
    }
}
