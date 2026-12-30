import Crypto
import Foundation
import Vapor

/// An authorization code and what it stands for. In memory: a code lives for minutes.
actor AuthorizationCodes {
    struct Request: Sendable {
        var clientID: String
        var redirectURI: String
        var challenge: String?
        var challengeIsPlain: Bool
        var grant: Grant
        var expires = Date().addingTimeInterval(300)
    }

    private var requests: [String: Request] = [:]

    func add(_ request: Request) -> String {
        requests = requests.filter { $0.value.expires > Date() }
        let code = Identifier.secret()
        requests[code] = request
        return code
    }

    /// Once only.
    func take(_ code: String) -> Request? {
        guard let request = requests.removeValue(forKey: code), request.expires > Date() else { return nil }
        return request
    }
}

/// Applications take each `state` once, but the sign-in page can outlive it: the Back
/// button returns to a page whose request is used up. This remembers which ones are, and
/// who was picked there while the application starts a new sign-in.
actor SignInRestarts {
    struct Choice: Sendable {
        var clientID: String
        var userID: String
        var groups: [String]?
        var fault: TokenFault?
        var expires = Date().addingTimeInterval(60)
    }

    private struct Used: Hashable {
        var clientID: String
        var state: String
    }

    private var used: [Used: Date] = [:]
    private var choices: [String: Choice] = [:]

    func markUsed(clientID: String, state: String?) {
        guard let state else { return }
        used = used.filter { $0.value > Date() }
        used[Used(clientID: clientID, state: state)] = Date().addingTimeInterval(24 * 3600)
    }

    func isUsed(clientID: String, state: String?) -> Bool {
        state.map { used[Used(clientID: clientID, state: $0)] != nil } ?? false
    }

    func keep(_ choice: Choice) -> String {
        choices = choices.filter { $0.value.expires > Date() }
        let id = Identifier.secret()
        choices[id] = choice
        return id
    }

    /// Once only, and only for the application it was made for.
    func take(_ id: String?, clientID: String) -> Choice? {
        guard let id, let choice = choices[id], choice.clientID == clientID else { return nil }
        choices[id] = nil
        return choice.expires > Date() ? choice : nil
    }
}

/// OpenID Connect: the authorization code flow, with or without PKCE.
struct OIDCRoutes: RouteCollection {
    let service: Service
    static let tokenLifetime = 3600
    static let cookie = "squawk_user"
    static let restartCookie = "squawk_restart"

    func boot(routes: any RoutesBuilder) throws {
        routes.get(".well-known", "openid-configuration", use: discovery)
        routes.get(".well-known", "oauth-authorization-server", use: discovery)
        routes.get("jwks") { _ in Response.json(try await service.store.keys.jwks()) }
        routes.get("authorize", use: authorize)
        routes.post("authorize", use: decide)
        routes.post("token", use: token)
        routes.get("userinfo", use: userInfo)
        routes.post("userinfo", use: userInfo)
        routes.get("logout", use: logOut)
        routes.post("logout", use: logOut)
    }

    func discovery(_ req: Request) async throws -> Response {
        let issuer = service.issuer
        return .json([
            "issuer": .string(issuer),
            "authorization_endpoint": .string("\(issuer)/authorize"),
            "token_endpoint": .string("\(issuer)/token"),
            "userinfo_endpoint": .string("\(issuer)/userinfo"),
            "jwks_uri": .string("\(issuer)/jwks"),
            "end_session_endpoint": .string("\(issuer)/logout"),
            "response_types_supported": ["code"],
            "response_modes_supported": ["query"],
            "grant_types_supported": ["authorization_code", "refresh_token", "client_credentials"],
            "subject_types_supported": ["public"],
            "id_token_signing_alg_values_supported": ["RS256"],
            "token_endpoint_auth_methods_supported": ["client_secret_basic", "client_secret_post", "none"],
            "code_challenge_methods_supported": ["S256", "plain"],
            "scopes_supported": ["openid", "profile", "email", "groups", "offline_access", "ssf.manage", "ssf.read"],
            "claims_supported": [
                "sub", "name", "given_name", "family_name", "preferred_username", "email", "email_verified", "groups",
            ],
        ])
    }

    // MARK: - Signing in

    /// The query of an authorization request.
    struct AuthorizationRequest: Sendable {
        var clientID: String
        var redirectURI: String
        var scope: String
        var state: String?
        var nonce: String?
        var challenge: String?
        var challengeMethod: String?
        var prompt: String?
        var loginHint: String?

        /// Throws what can't go back to the application, because it isn't clear where that is.
        init(_ query: URLQueryContainer, directory: Directory) throws {
            func value(_ name: String) -> String? {
                (try? query.get(String.self, at: name)).flatMap { $0.isEmpty ? nil : $0 }
            }
            guard let clientID = value("client_id") else {
                throw Abort(.badRequest, reason: "The application sent no client_id.")
            }
            guard let redirectURI = value("redirect_uri"), let url = URLComponents(string: redirectURI),
                let scheme = url.scheme?.lowercased(), !["javascript", "data", "vbscript"].contains(scheme)
            else {
                throw Abort(.badRequest, reason: "The application sent no redirect_uri, or one that isn't a URL.")
            }
            let allowed = directory.application(clientID: clientID)?.redirectURIs ?? []
            guard allowed.isEmpty || allowed.contains(redirectURI) else {
                throw Abort(
                    .badRequest,
                    reason: "The redirect_uri \(redirectURI) is not one of this application's: "
                        + allowed.joined(separator: ", "))
            }
            self.clientID = clientID
            self.redirectURI = redirectURI
            scope = value("scope") ?? "openid"
            state = value("state")
            nonce = value("nonce")
            challenge = value("code_challenge")
            challengeMethod = value("code_challenge_method")
            prompt = value("prompt")
            loginHint = value("login_hint")
        }

        func redirect(_ parameters: [(String, String)], issuer: String) -> Response {
            var url = URLComponents(string: redirectURI) ?? URLComponents()
            var items = url.queryItems ?? []
            items += parameters.map { URLQueryItem(name: $0.0, value: $0.1) }
            if let state { items.append(URLQueryItem(name: "state", value: state)) }
            items.append(URLQueryItem(name: "iss", value: issuer))
            url.queryItems = items
            // A form decodes + as a space, and URLComponents leaves it alone.
            url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            return Response(
                status: .seeOther, headers: ["Location": url.string ?? redirectURI, "Cache-Control": "no-store"])
        }
    }

    func authorize(_ req: Request) async throws -> Response {
        let directory = await service.store.directory
        let request: AuthorizationRequest
        do {
            request = try AuthorizationRequest(req.query, directory: directory)
        } catch let error as Abort {
            await note("Sign-in request refused", req, ok: false, note: error.reason)
            return .html(Pages.message(title: "This sign-in can't start", text: error.reason), status: .badRequest)
        }
        guard req.query[String.self, at: "response_type"] == "code" else {
            await note("Sign-in request refused", req, ok: false, note: "Only response_type=code is supported")
            return request.redirect([("error", "unsupported_response_type")], issuer: service.issuer)
        }
        if let choice = await service.restarts.take(
            req.cookies[Self.restartCookie]?.string, clientID: request.clientID),
            let user = directory.user(choice.userID)
        {
            let response = try await signIn(user, request, req, groups: choice.groups, fault: choice.fault)
            response.cookies[Self.restartCookie] = HTTPCookies.Value(
                string: "", expires: Date(timeIntervalSince1970: 0), path: "/authorize")
            return response
        }
        if let user = directory.user(directory.settings.automaticUserID) {
            return try await signIn(user, request, req)
        }
        if request.prompt == "none" {
            guard let user = directory.user(req.cookies[Self.cookie]?.string) else {
                return request.redirect([("error", "login_required")], issuer: service.issuer)
            }
            return try await signIn(user, request, req)
        }
        return .html(
            Pages.signIn(
                directory: directory, request: request, query: req.url.query ?? "",
                isUsed: await service.restarts.isUsed(clientID: request.clientID, state: request.state),
                currentUserID: req.cookies[Self.cookie]?.string))
    }

    /// The form on the sign-in page. The original query comes along in the URL.
    func decide(_ req: Request) async throws -> Response {
        struct Choice: Content {
            var user: String?
            var action: String?
            var fault: String?
            var customGroups: String?
            var groups: [String]?
        }
        let directory = await service.store.directory
        let request = try AuthorizationRequest(req.query, directory: directory)
        let choice = try req.content.decode(Choice.self)
        if choice.action == "deny" {
            await note("Sign-in denied", req, ok: true, application: request.clientID)
            return request.redirect(
                [("error", "access_denied"), ("error_description", "Denied on the sign-in page")],
                issuer: service.issuer)
        }
        let user: User
        if choice.action == "new" {
            user = try await service.store.update { directory in
                let new = SampleData.randomUser(avoiding: Set(directory.users.map(\.username)))
                directory.users.append(new)
                return new
            }
            await service.provisioner.directoryChanged()
        } else {
            guard let known = directory.user(choice.user) else {
                throw Abort(.badRequest, reason: "That person is no longer in the directory")
            }
            user = known
        }
        let groups = choice.customGroups == nil ? nil : choice.groups ?? []
        let fault = choice.fault.flatMap(TokenFault.init(rawValue:))
        if let start = directory.application(clientID: request.clientID)?.signInURL,
            await service.restarts.isUsed(clientID: request.clientID, state: request.state)
        {
            let id = await service.restarts.keep(
                .init(clientID: request.clientID, userID: user.id, groups: groups, fault: fault))
            await note(
                "Starting a new sign-in as \(user.displayName)", req, ok: true, application: request.clientID,
                note: "This page's sign-in was used already")
            let response = Response(status: .seeOther, headers: ["Location": start, "Cache-Control": "no-store"])
            response.cookies[Self.restartCookie] = HTTPCookies.Value(
                string: id, maxAge: 60, path: "/authorize", isSecure: service.issuer.hasPrefix("https:"),
                isHTTPOnly: true, sameSite: .lax)
            return response
        }
        return try await signIn(user, request, req, groups: groups, fault: fault)
    }

    private func signIn(
        _ user: User, _ request: AuthorizationRequest, _ req: Request, groups: [String]? = nil,
        fault: TokenFault? = nil
    ) async throws -> Response {
        let grant = Grant(
            userID: user.id, clientID: request.clientID, scope: request.scope, nonce: request.nonce, groups: groups,
            fault: fault)
        let code = await service.codes.add(
            .init(
                clientID: request.clientID, redirectURI: request.redirectURI, challenge: request.challenge,
                challengeIsPlain: request.challengeMethod != "S256", grant: grant))
        await service.restarts.markUsed(clientID: request.clientID, state: request.state)
        await note(
            "\(user.displayName) signed in", req, ok: true, application: request.clientID,
            note: fault.map { "With a fault in the ID token: \($0.rawValue)" })
        let response = request.redirect([("code", code)], issuer: service.issuer)
        response.cookies[Self.cookie] = HTTPCookies.Value(
            string: user.id, path: "/", isSecure: service.issuer.hasPrefix("https:"), isHTTPOnly: true, sameSite: .lax)
        return response
    }

    // MARK: - Tokens

    /// An OAuth error, which has its own format.
    struct OAuthError: Error {
        var code: String
        var description: String
        var status: HTTPStatus = .badRequest
    }

    func token(_ req: Request) async throws -> Response {
        let form = (try? req.content.decode([String: String].self)) ?? [:]
        let (clientID, secret) = Self.credentials(req, form)
        let shown = JSONValue.object(
            form.filter { !["client_secret", "code_verifier", "refresh_token"].contains($0.key) }
                .mapValues { .string($0) })
        do {
            let answer = try await issueTokens(form, clientID: clientID, secret: secret)
            var readable = answer.object ?? [:]
            for name in ["access_token", "id_token"] {
                if let claims = readable[name]?.string.flatMap(Transmitter.claims) { readable[name] = claims }
            }
            readable["refresh_token"] = readable["refresh_token"].map { _ in "(hidden)" }
            await service.log.add(
                Activity(
                    kind: .oidc, title: "Tokens issued", ok: true, application: await name(of: clientID),
                    request: "POST /token", status: 200, sent: .object(readable), received: shown))
            return .json(answer)
        } catch let error as OAuthError {
            await service.log.add(
                Activity(
                    kind: .oidc, title: "Token request refused", ok: false, application: await name(of: clientID),
                    request: "POST /token", status: Int(error.status.code), received: shown, note: error.description))
            return .json(
                ["error": .string(error.code), "error_description": .string(error.description)], status: error.status)
        }
    }

    private static func credentials(_ req: Request, _ form: [String: String]) -> (id: String?, secret: String?) {
        if let basic = req.headers.basicAuthorization {
            // RFC 6749 wants both form-encoded first.
            func decoded(_ text: String) -> String {
                text.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? text
            }
            return (decoded(basic.username), decoded(basic.password))
        }
        return (form["client_id"], form["client_secret"])
    }

    private func issueTokens(_ form: [String: String], clientID: String?, secret: String?) async throws -> JSONValue {
        let directory = await service.store.directory
        let application = directory.application(clientID: clientID)
        // A client without a secret is a public one. A wrong secret is always wrong.
        if let application, let secret, secret != application.clientSecret {
            throw OAuthError(
                code: "invalid_client", description: "The client secret is wrong", status: .unauthorized)
        }
        switch form["grant_type"] {
        case "authorization_code":
            guard let code = form["code"], let request = await service.codes.take(code) else {
                throw OAuthError(code: "invalid_grant", description: "The code is unknown, used or expired")
            }
            guard clientID == request.clientID else {
                throw OAuthError(code: "invalid_grant", description: "The code belongs to another client")
            }
            guard form["redirect_uri"] == request.redirectURI else {
                throw OAuthError(
                    code: "invalid_grant",
                    description: "redirect_uri isn't the one of the sign-in, which was \(request.redirectURI)")
            }
            if let challenge = request.challenge {
                let verifier = form["code_verifier"] ?? ""
                let computed =
                    request.challengeIsPlain
                    ? verifier : Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
                guard computed == challenge else {
                    throw OAuthError(code: "invalid_grant", description: "code_verifier doesn't match code_challenge")
                }
            }
            let grant = request.grant
            try await service.store.update { $0.grants.append(grant) }
            return try await tokens(for: grant, refreshed: false)

        case "refresh_token":
            guard let grant = directory.grants.first(where: { $0.refreshToken == form["refresh_token"] }),
                grant.clientID == clientID
            else { throw OAuthError(code: "invalid_grant", description: "The refresh token is unknown") }
            guard directory.user(grant.userID)?.active == true else {
                throw OAuthError(code: "invalid_grant", description: "This person is disabled or gone")
            }
            return try await tokens(for: grant, refreshed: true)

        case "client_credentials":
            guard let application, secret != nil else {
                throw OAuthError(
                    code: "invalid_client", description: "This needs an application with its client secret",
                    status: .unauthorized)
            }
            let scope = form["scope"] ?? "ssf.manage ssf.read"
            let claims = accessClaims(subject: application.clientID, clientID: application.clientID, scope: scope)
                .overlaid(with: ["token_use": "client"])
            return [
                "access_token": .string(try await service.store.keys.sign(.object(claims), type: "at+jwt")),
                "token_type": "Bearer", "expires_in": .int(Self.tokenLifetime), "scope": .string(scope),
            ]

        default:
            throw OAuthError(
                code: "unsupported_grant_type", description: "Unknown grant_type \(form["grant_type"] ?? "(none)")")
        }
    }

    private func accessClaims(subject: String, clientID: String, scope: String) -> [String: JSONValue] {
        let now = Int(Date().timeIntervalSince1970)
        return [
            "iss": .string(service.issuer), "sub": .string(subject), "aud": .string(clientID),
            "client_id": .string(clientID), "scope": .string(scope), "jti": .string(Identifier.make()),
            "iat": .int(now), "exp": .int(now + Self.tokenLifetime),
        ]
    }

    private func tokens(for grant: Grant, refreshed: Bool) async throws -> JSONValue {
        let directory = await service.store.directory
        guard let user = directory.user(grant.userID) else {
            throw OAuthError(code: "invalid_grant", description: "This person is gone")
        }
        let keys = await service.store.keys
        let now = Int(Date().timeIntervalSince1970)
        let access = accessClaims(subject: user.id, clientID: grant.clientID, scope: grant.scope)
            .overlaid(with: ["token_use": "access", "grant": .string(grant.id)])

        var claims: [String: JSONValue] = [
            "iss": .string(service.issuer), "aud": .string(grant.clientID), "sid": .string(grant.id),
            "auth_time": .int(Int(grant.signedInAt.timeIntervalSince1970)),
            "iat": .int(now), "exp": .int(now + Self.tokenLifetime),
        ]
        if let nonce = grant.nonce { claims["nonce"] = .string(nonce) }
        claims = claims.overlaid(with: Self.userClaims(user, grant: grant, in: directory))
        switch grant.fault {
        case .wrongIssuer: claims["iss"] = "https://somebody-else.example"
        case .wrongAudience: claims["aud"] = "somebody-else"
        case .wrongNonce: claims["nonce"] = "not-the-nonce-you-sent"
        case .expired:
            claims["iat"] = .int(now - 2 * Self.tokenLifetime)
            claims["exp"] = .int(now - Self.tokenLifetime)
        default: break
        }
        return [
            "access_token": .string(try keys.sign(.object(access), type: "at+jwt")),
            "id_token": .string(try keys.sign(.object(claims), fault: grant.fault)),
            "refresh_token": .string(grant.refreshToken),
            "token_type": "Bearer", "expires_in": .int(Self.tokenLifetime), "scope": .string(grant.scope),
        ]
    }

    /// Everything about a person, whatever scopes were asked for: a claim that is
    /// missing because of a scope is a puzzle that a test tool shouldn't set.
    static func userClaims(_ user: User, grant: Grant, in directory: Directory) -> [String: JSONValue] {
        var claims: [String: JSONValue] = [
            "sub": .string(user.id),
            "name": .string(user.displayName),
            "preferred_username": .string(user.username),
        ]
        if !user.givenName.isEmpty { claims["given_name"] = .string(user.givenName) }
        if !user.familyName.isEmpty { claims["family_name"] = .string(user.familyName) }
        if !user.email.isEmpty {
            claims["email"] = .string(user.email)
            claims["email_verified"] = .bool(user.emailVerified)
        }
        let groupsClaim = directory.application(clientID: grant.clientID)?.groupsClaim ?? "groups"
        if !groupsClaim.isEmpty {
            let names = grant.groups ?? directory.groupNames(of: user.id)
            claims[groupsClaim] = .array(names.map { .string($0) })
        }
        return claims.overlaid(with: user.claims)
    }

    func userInfo(_ req: Request) async throws -> Response {
        let directory = await service.store.directory
        guard let token = req.headers.bearerAuthorization?.token,
            let claims = await service.store.keys.verifiedClaims(of: token),
            claims["token_use"]?.string == "access",
            (claims["exp"]?.int ?? 0) > Int(Date().timeIntervalSince1970),
            let grant = directory.grants.first(where: { $0.id == claims["grant"]?.string }),
            let user = directory.user(grant.userID)
        else {
            await note("UserInfo refused", req, ok: false, note: "The access token is missing, unknown or expired")
            throw Abort(
                .unauthorized, headers: ["WWW-Authenticate": "Bearer error=\"invalid_token\""],
                reason: "The access token is missing, unknown or expired")
        }
        let answer = JSONValue.object(Self.userClaims(user, grant: grant, in: directory))
        await service.log.add(
            Activity(
                kind: .oidc, title: "UserInfo for \(user.displayName)", ok: true,
                application: await name(of: grant.clientID), request: "\(req.method) /userinfo", status: 200,
                sent: answer))
        return .json(answer)
    }

    // MARK: - Signing out

    func logOut(_ req: Request) async throws -> Response {
        let form = (try? req.content.decode([String: String].self)) ?? [:]
        func value(_ name: String) -> String? { req.query[String.self, at: name] ?? form[name] }
        await note("Signed out", req, ok: true, application: value("client_id"))
        let response: Response
        if let target = value("post_logout_redirect_uri"), var url = URLComponents(string: target),
            ["http", "https"].contains(url.scheme?.lowercased() ?? "")
        {
            if let state = value("state") {
                url.queryItems = (url.queryItems ?? []) + [URLQueryItem(name: "state", value: state)]
            }
            response = Response(status: .seeOther, headers: ["Location": url.string ?? target])
        } else {
            response = .html(Pages.message(title: "Signed out", text: "You can close this page."))
        }
        response.cookies[Self.cookie] = .expired
        return response
    }

    // MARK: - Log

    private func name(of clientID: String?) async -> String? {
        await service.store.directory.application(clientID: clientID)?.name ?? clientID
    }

    private func note(
        _ title: String, _ req: Request, ok: Bool, application clientID: String? = nil, note: String? = nil
    ) async {
        let query = (try? req.query.decode([String: String].self)) ?? [:]
        await service.log.add(
            Activity(
                kind: .oidc, title: title, ok: ok, application: await name(of: clientID ?? query["client_id"]),
                request: "\(req.method) \(req.url.path)",
                received: query.isEmpty ? nil : .object(query.mapValues { .string($0) }), note: note))
    }
}
