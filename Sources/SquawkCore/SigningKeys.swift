import Crypto
import CryptoExtras
import Foundation

/// RS256, because OIDC providers must have it and the CAEP interoperability
/// profile allows nothing else for security event tokens.
struct SigningKey: Sendable {
    let id: String
    private let key: _RSA.Signing.PrivateKey

    init() throws {
        key = try _RSA.Signing.PrivateKey(keySize: .bits2048)
        id = String(Identifier.make().prefix(8))
    }

    init(_ record: SigningKeyRecord) throws {
        key = try _RSA.Signing.PrivateKey(pemRepresentation: record.pem)
        id = record.id
    }

    var record: SigningKeyRecord { SigningKeyRecord(id: id, pem: key.pemRepresentation) }

    func jwk() throws -> JSONValue {
        let numbers = try key.publicKey.getKeyPrimitives()
        return [
            "kty": "RSA", "use": "sig", "alg": "RS256", "kid": .string(id),
            "n": .string(numbers.modulus.base64URL), "e": .string(numbers.publicExponent.base64URL),
        ]
    }

    func sign(_ claims: JSONValue, type: String = "JWT") throws -> String {
        let header: JSONValue = ["alg": "RS256", "typ": .string(type), "kid": .string(id)]
        let input = header.encoded().base64URL + "." + claims.encoded().base64URL
        let signature = try key.signature(for: SHA256.hash(data: Data(input.utf8)), padding: .insecurePKCS1v1_5)
        return input + "." + signature.rawRepresentation.base64URL
    }

    func verifiedClaims(of token: String) -> JSONValue? {
        let parts = token.split(separator: ".")
        guard parts.count == 3, let payload = Data(base64URL: parts[1]), let signature = Data(base64URL: parts[2]),
            key.publicKey.isValidSignature(
                _RSA.Signing.RSASignature(rawRepresentation: signature),
                for: SHA256.hash(data: Data("\(parts[0]).\(parts[1])".utf8)), padding: .insecurePKCS1v1_5)
        else { return nil }
        return try? JSONValue(parsing: payload)
    }
}

/// The keys in use, newest first.
struct KeyRing: Sendable {
    private(set) var keys: [SigningKey]

    init(_ records: [SigningKeyRecord]) throws {
        keys = try records.map(SigningKey.init)
        if keys.isEmpty { keys = [try SigningKey()] }
    }

    /// The previous key stays published, because tokens signed with it are still around.
    mutating func rotate() throws {
        keys = [try SigningKey()] + keys.prefix(1)
    }

    func jwks() throws -> JSONValue { ["keys": .array(try keys.map { try $0.jwk() })] }

    /// Signs, or signs in the way that the fault asks for. Faults in the claims are
    /// up to the caller, who knows what the claims mean.
    func sign(_ claims: JSONValue, type: String = "JWT", fault: TokenFault? = nil) throws -> String {
        switch fault {
        case .unknownKey:
            return try SigningKey().sign(claims, type: type)
        case .badSignature:
            // The right key ID, but the signature of something else.
            let token = try keys[0].sign(claims, type: type)
            let other = try keys[0].sign(["not": "this"], type: type)
            let signed = token.split(separator: ".").prefix(2).joined(separator: ".")
            return signed + "." + (other.split(separator: ".").last ?? "")
        default:
            return try keys[0].sign(claims, type: type)
        }
    }

    func verifiedClaims(of token: String) -> JSONValue? {
        for key in keys {
            if let claims = key.verifiedClaims(of: token) { return claims }
        }
        return nil
    }
}
