import Foundation

struct User: Codable, Sendable, Identifiable, Equatable {
    /// Also the `sub` claim and the SCIM `externalId`.
    var id: String = Identifier.make()
    var username: String
    var givenName: String = ""
    var familyName: String = ""
    var email: String = ""
    var emailVerified: Bool = true
    var active: Bool = true
    /// Added to ID tokens and UserInfo, replacing the usual claim of the same name.
    var claims: [String: JSONValue] = [:]
    /// Added to the SCIM resource in the same way.
    var scimAttributes: [String: JSONValue] = [:]

    var displayName: String {
        let name = [givenName, familyName].filter { !$0.isEmpty }.joined(separator: " ")
        return name.isEmpty ? username : name
    }
}

struct Group: Codable, Sendable, Identifiable, Equatable {
    var id: String = Identifier.make()
    var name: String
    var memberIDs: [String] = []
}

/// One application under test: an OIDC client, a SCIM server and an SSF receiver.
/// Each part works without the others.
struct Application: Codable, Sendable, Identifiable, Equatable {
    var id: String = Identifier.make()
    var name: String
    var clientID: String
    var clientSecret: String = Identifier.secret()
    /// Empty accepts any redirect URI.
    var redirectURIs: [String] = []
    /// Where the application starts a sign-in. Optional, since older data files lack it.
    var signInURL: String?
    var groupsClaim: String = "groups"
    var scim: SCIMTarget = SCIMTarget()
    /// The bearer token the application manages its SSF streams with.
    var ssfToken: String = Identifier.secret()
    /// The `aud` of its security event tokens. Empty uses the client ID.
    var ssfAudience: String = ""

    var audience: String { ssfAudience.isEmpty ? clientID : ssfAudience }
}

struct SCIMTarget: Codable, Sendable, Equatable {
    enum UpdateMethod: String, Codable, Sendable { case put, patch }

    /// Such as `https://app.example.com/scim/v2`. Empty turns provisioning off.
    var baseURL: String = ""
    var token: String = ""
    /// Push every change as it is made, rather than when somebody asks.
    var automatic: Bool = false
    var updateMethod: UpdateMethod = .patch
    /// Only these groups and the people in them. Nil is everybody.
    var groupIDs: [String]?
}

/// What an application is known to have: the ID it gave a user or group, and the
/// resource last sent. Comparing that with the directory gives the work to do.
struct SCIMLink: Codable, Sendable, Equatable {
    var remoteID: String
    var sent: JSONValue
}

struct SCIMLinks: Codable, Sendable, Equatable {
    var users: [String: SCIMLink] = [:]
    var groups: [String: SCIMLink] = [:]
}

struct SSFStream: Codable, Sendable, Identifiable, Equatable {
    enum Status: String, Codable, Sendable { case enabled, paused, disabled }

    struct PendingEvent: Codable, Sendable, Equatable {
        var jti: String
        var token: String
        var summary: String
    }

    var id: String = Identifier.make()
    var applicationID: String
    var createdAt = Date()
    var description: String?
    /// Nil is a poll stream.
    var pushURL: String?
    var pushAuthorization: String?
    var eventsRequested: [String]?
    var status: Status = .enabled
    var statusReason: String?
    /// Subjects the receiver opted out of. All others are in the stream.
    var removedSubjects: [JSONValue] = []
    /// Waiting for a poll, or for a paused stream to go on.
    var pending: [PendingEvent] = []

    var eventsDelivered: [String] {
        guard let eventsRequested, !eventsRequested.isEmpty else { return EventCatalog.types }
        return EventCatalog.types.filter(eventsRequested.contains)
    }
}

/// Something wrong with a token on purpose, to see that the application refuses it.
enum TokenFault: String, Codable, Sendable, CaseIterable {
    case badSignature = "bad_signature"
    case unknownKey = "unknown_key"
    case wrongIssuer = "wrong_issuer"
    case wrongAudience = "wrong_audience"
    case expired
    case wrongNonce = "wrong_nonce"
}

/// One sign-in. Its tokens refer to it, and refreshing them goes on from it.
struct Grant: Codable, Sendable, Identifiable {
    var id: String = Identifier.make()
    var userID: String
    var clientID: String
    var scope: String
    var nonce: String?
    var signedInAt = Date()
    var refreshToken: String = Identifier.secret()
    /// Group names chosen for this sign-in in place of the user's own.
    var groups: [String]?
    var fault: TokenFault?
}

struct Settings: Codable, Sendable, Equatable {
    /// Skips the sign-in page, for tests that run without anybody watching.
    var automaticUserID: String?
}

struct SigningKeyRecord: Codable, Sendable {
    var id: String
    var pem: String
}

/// Everything that is kept between restarts.
struct Directory: Codable, Sendable {
    var users: [User] = []
    var groups: [Group] = []
    var applications: [Application] = []
    var scimLinks: [String: SCIMLinks] = [:]
    var streams: [SSFStream] = []
    var grants: [Grant] = []
    var settings = Settings()
    /// The newest is first and signs. Older ones stay in the JWKS.
    var keys: [SigningKeyRecord] = []

    func user(_ id: String?) -> User? { users.first { $0.id == id } }
    func application(_ id: String?) -> Application? { applications.first { $0.id == id } }
    func application(clientID: String?) -> Application? { applications.first { $0.clientID == clientID } }
    func groupNames(of userID: String) -> [String] {
        groups.filter { $0.memberIDs.contains(userID) }.map(\.name)
    }
}

enum Identifier {
    static func make() -> String { UUID().uuidString.lowercased() }

    static func secret() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<4).flatMap { _ in withUnsafeBytes(of: generator.next()) { Array($0) } }
        return Data(bytes).base64URL
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URL text: some StringProtocol) {
        var text = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        text += String(repeating: "=", count: (4 - text.count % 4) % 4)
        self.init(base64Encoded: text)
    }
}
