import Foundation

/// The events of CAEP 1.0 and RISC 1.0, with a payload to start from.
struct EventKind: Codable, Sendable {
    var type: String
    var title: String
    var family: String
    var meaning: String
    /// Without `event_timestamp`, which is added when the event is sent.
    var example: JSONValue
}

enum EventCatalog {
    static let verification = "https://schemas.openid.net/secevent/ssf/event-type/verification"
    static let streamUpdated = "https://schemas.openid.net/secevent/ssf/event-type/stream-updated"

    static let kinds: [EventKind] = [
        caep(
            "session-revoked", "Session revoked", "Sign this person out everywhere.",
            ["initiating_entity": "admin", "reason_admin": ["en": "Signed out by an administrator"]]),
        caep(
            "credential-change", "Credential changed", "A password, passkey or certificate was added or changed.",
            [
                "credential_type": "password", "change_type": "update", "initiating_entity": "user",
                "reason_admin": ["en": "Password changed"],
            ]),
        caep(
            "token-claims-change", "Token claims changed", "Something in the ID token is no longer true.",
            ["claims": ["groups": ["Support"]]]),
        caep(
            "assurance-level-change", "Assurance level changed", "The sign-in got stronger or weaker.",
            [
                "namespace": "NIST-AAL", "current_level": "nist-aal1", "previous_level": "nist-aal2",
                "change_direction": "decrease",
            ]),
        caep(
            "device-compliance-change", "Device compliance changed", "The device now meets the rules, or doesn't.",
            [
                "current_status": "not-compliant", "previous_status": "compliant",
                "reason_admin": ["en": "Disk encryption is off"],
            ]),
        caep(
            "risk-level-change", "Risk level changed", "How risky this person looks has changed.",
            [
                "principal": "USER", "current_level": "HIGH", "previous_level": "LOW",
                "risk_reason": "PASSWORD_FOUND_IN_DATA_BREACH",
            ]),
        caep(
            "session-established", "Session established", "This person signed in at the provider.",
            ["acr": "AAL2", "amr": ["otp"]]),
        caep(
            "session-presented", "Session presented", "The provider saw this session in use.",
            ["ext_id": "session-1"]),
        risc(
            "account-disabled", "Account disabled", "The account is off and may come back.",
            ["reason": "hijacking"]),
        risc("account-enabled", "Account enabled", "The account is on again.", [:]),
        risc("account-purged", "Account purged", "The account was deleted for good.", [:]),
        risc(
            "credential-compromise", "Credential compromised", "A password or key of this person leaked.",
            ["credential_type": "password", "reason_admin": ["en": "Found in a leak"]]),
        risc(
            "account-credential-change-required", "Credential change required",
            "This person had to change a credential.", [:]),
        risc(
            "identifier-changed", "Identifier changed", "The email address in the subject was replaced.",
            ["new-value": "new.address@example.com"]),
        risc("identifier-recycled", "Identifier recycled", "The email address now belongs to somebody else.", [:]),
        risc("recovery-activated", "Recovery started", "This person started an account recovery.", [:]),
        risc(
            "recovery-information-changed", "Recovery information changed", "A recovery address or number changed.",
            [:]),
        risc("opt-in", "Opted in", "This account takes part in RISC event exchange.", [:]),
        risc("opt-out-initiated", "Opt-out started", "This account asked to leave the event exchange.", [:]),
        risc("opt-out-cancelled", "Opt-out cancelled", "This account stays in the event exchange.", [:]),
        risc("opt-out-effective", "Opted out", "This account has left the event exchange.", [:]),
        risc(
            "sessions-revoked", "Sessions revoked (old)", "Deprecated in favor of the CAEP session-revoked event.",
            [:]),
    ]

    static let types = kinds.map(\.type)

    private static func caep(_ name: String, _ title: String, _ meaning: String, _ example: JSONValue) -> EventKind {
        EventKind(
            type: "https://schemas.openid.net/secevent/caep/event-type/\(name)", title: title, family: "CAEP",
            meaning: meaning, example: example)
    }

    private static func risc(_ name: String, _ title: String, _ meaning: String, _ example: JSONValue) -> EventKind {
        EventKind(
            type: "https://schemas.openid.net/secevent/risc/event-type/\(name)", title: title, family: "RISC",
            meaning: meaning, example: example)
    }
}
