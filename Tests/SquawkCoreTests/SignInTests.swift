import Crypto
import CryptoExtras
import Foundation
import Testing

@testable import SquawkCore

@Suite struct SignInTests {
    static let redirectURI = "http://127.0.0.1:1/callback"
    static let verifier = "a-code-verifier-that-is-long-enough-for-the-rfc-7636"

    static func query(_ extra: [String: String] = [:]) -> String {
        var parameters = [
            "client_id": "app", "redirect_uri": redirectURI, "response_type": "code",
            "scope": "openid profile email", "state": "a+b c", "nonce": "n-1",
            "code_challenge": Data(SHA256.hash(data: Data(verifier.utf8))).base64URL, "code_challenge_method": "S256",
        ]
        parameters.merge(extra) { $1 }
        return "/authorize?" + parameters.map { "\($0.key)=\(Lab.escape($0.value))" }.joined(separator: "&")
    }

    static func redeem(_ code: String?, _ lab: Lab, _ extra: [String: String] = [:]) async throws -> Lab.Answer {
        let form = [
            "grant_type": "authorization_code", "code": code ?? "", "redirect_uri": redirectURI,
            "client_id": "app", "client_secret": "secret", "code_verifier": verifier,
        ]
        return try await lab.post(form: form.merging(extra) { $1 }, to: "/token")
    }

    /// Checks the signature against the published keys, as an application would.
    static func verified(_ token: String?, _ lab: Lab) async throws -> JSON? {
        let parts = (token ?? "").split(separator: ".").map(String.init)
        guard parts.count == 3, let header = Data(base64URL: parts[0]).flatMap({ try? JSON(parsing: $0) }) else {
            return nil
        }
        let keys = try await lab.send("GET", "/jwks").json["keys"]?.array ?? []
        guard let key = keys.first(where: { $0["kid"] == header["kid"] }),
            let modulus = key["n"]?.string.flatMap({ Data(base64URL: $0) }),
            let exponent = key["e"]?.string.flatMap({ Data(base64URL: $0) }),
            let signature = Data(base64URL: parts[2]), let payload = Data(base64URL: parts[1])
        else { return nil }
        let publicKey = try _RSA.Signing.PublicKey(n: modulus, e: exponent)
        let isValid = publicKey.isValidSignature(
            .init(rawRepresentation: signature), for: SHA256.hash(data: Data("\(parts[0]).\(parts[1])".utf8)),
            padding: .insecurePKCS1v1_5)
        return isValid ? try JSON(parsing: payload) : nil
    }

    @Test func aPersonSignsInWithTheirGroups() async throws {
        try await Lab.run { lab in
            _ = try await lab.createApplication(["name": "App", "clientID": "app", "clientSecret": "secret"])
            try await lab.api("PUT", "users/\(alice)", ["claims": ["department": "R&D"]])

            let page = try await lab.send("GET", Self.query())
            #expect(page.status == 200)
            #expect(page.text.contains("Alice Moreau"))

            let chosen = try await lab.post(form: ["user": alice], to: Self.query())
            #expect(chosen.status == 303)
            #expect(chosen.redirect["state"] == "a+b c")

            let tokens = try await Self.redeem(chosen.redirect["code"], lab)
            #expect(tokens.status == 200)
            let claims = try #require(try await Self.verified(tokens.json["id_token"]?.string, lab))
            #expect(claims["iss"]?.string == lab.url)
            #expect(claims["aud"] == "app")
            #expect(claims["sub"]?.string == alice)
            #expect(claims["nonce"] == "n-1")
            #expect(claims["email"] == "alice@example.com")
            #expect(claims["email_verified"] == true)
            #expect(claims["groups"] == ["Admins", "Engineering"])
            #expect(claims["department"] == "R&D")

            let access = tokens.json["access_token"]?.string ?? ""
            let info = try await lab.send("GET", "/userinfo", headers: ["Authorization": "Bearer \(access)"])
            #expect(info.json["sub"]?.string == alice)
            #expect(info.json["groups"] == ["Admins", "Engineering"])
        }
    }

    @Test func aCodeWorksOnceAndOnlyForItsRequest() async throws {
        try await Lab.run { lab in
            _ = try await lab.createApplication(["name": "App", "clientID": "app", "clientSecret": "secret"])
            func code() async throws -> String? {
                try await lab.post(form: ["user": bob], to: Self.query()).redirect["code"]
            }
            let wrong: [([String: String], String)] = [
                (["client_secret": "other"], "invalid_client"),
                (["code_verifier": "other"], "invalid_grant"),
                (["redirect_uri": "http://127.0.0.1:1/other"], "invalid_grant"),
                (["client_id": "other"], "invalid_grant"),
                (["grant_type": "password"], "unsupported_grant_type"),
            ]
            for (change, expected) in wrong {
                let answer = try await Self.redeem(try await code(), lab, change)
                #expect(answer.json["error"]?.string == expected, "\(change)")
            }
            let good = try await code()
            #expect(try await Self.redeem(good, lab).status == 200)
            #expect(try await Self.redeem(good, lab).json["error"] == "invalid_grant")
        }
    }

    @Test func theSignInPageCanChangeTheToken() async throws {
        try await Lab.run { lab in
            let answer = try await lab.send(
                "POST", Self.query(), headers: ["Content-Type": "application/x-www-form-urlencoded"],
                body: "user=\(bob)&customGroups=1&groups%5B%5D=Admins&groups%5B%5D=Support")
            let tokens = try await Self.redeem(answer.redirect["code"], lab)
            let claims = try await Self.verified(tokens.json["id_token"]?.string, lab)
            #expect(claims?["groups"] == ["Admins", "Support"])

            let none = try await lab.post(form: ["user": bob, "customGroups": "1"], to: Self.query())
            let empty = try await Self.redeem(none.redirect["code"], lab)
            #expect(try await Self.verified(empty.json["id_token"]?.string, lab)?["groups"] == [])

            let denied = try await lab.post(form: ["action": "deny"], to: Self.query())
            #expect(denied.redirect["error"] == "access_denied")

            let new = try await lab.post(form: ["action": "new"], to: Self.query())
            let newTokens = try await Self.redeem(new.redirect["code"], lab)
            let newID = try await Self.verified(newTokens.json["id_token"]?.string, lab)?["sub"]?.string
            #expect(await lab.service.store.directory.user(newID) != nil)
        }
    }

    @Test(arguments: TokenFault.allCases) func aFaultBreaksOnlyWhatItSays(_ fault: TokenFault) async throws {
        try await Lab.run { lab in
            let answer = try await lab.post(form: ["user": alice, "fault": fault.rawValue], to: Self.query())
            let token = try await Self.redeem(answer.redirect["code"], lab).json["id_token"]?.string
            let claims = try #require(Transmitter.claims(of: token ?? ""))
            let isSigned = try await Self.verified(token, lab) != nil
            #expect(isSigned == ![.badSignature, .unknownKey].contains(fault))
            #expect((claims["iss"]?.string != lab.url) == (fault == .wrongIssuer))
            #expect((claims["aud"] != "app") == (fault == .wrongAudience))
            #expect((claims["nonce"] != "n-1") == (fault == .wrongNonce))
            #expect(((claims["exp"]?.int ?? 0) < Int(Date().timeIntervalSince1970)) == (fault == .expired))
        }
    }

    @Test func refreshingPicksUpChanges() async throws {
        try await Lab.run { lab in
            let answer = try await lab.post(form: ["user": bob], to: Self.query())
            let first = try await Self.redeem(answer.redirect["code"], lab)
            let form = [
                "grant_type": "refresh_token", "refresh_token": first.json["refresh_token"]?.string ?? "",
                "client_id": "app",
            ]
            try await lab.api("PUT", "groups/\(engineering)", ["memberIDs": []])
            let second = try await lab.post(form: form, to: "/token")
            let claims = try await Self.verified(second.json["id_token"]?.string, lab)
            #expect(claims?["groups"] == ["Contractors"])

            try await lab.api("PUT", "users/\(bob)", ["active": false])
            #expect(try await lab.post(form: form, to: "/token").json["error"] == "invalid_grant")
        }
    }

    @Test func signingInWithoutThePage() async throws {
        try await Lab.run { lab in
            let silent = Self.query(["prompt": "none"])
            #expect(try await lab.send("GET", silent).redirect["error"] == "login_required")
            let cookie = ["Cookie": "\(OIDCRoutes.cookie)=\(alice)"]
            #expect(try await lab.send("GET", silent, headers: cookie).redirect["code"] != nil)

            try await lab.api("PUT", "settings", ["automaticUserID": .string(bob)])
            let automatic = try await lab.send("GET", Self.query())
            let tokens = try await Self.redeem(automatic.redirect["code"], lab)
            #expect(Transmitter.claims(of: tokens.json["id_token"]?.string ?? "")?["sub"]?.string == bob)
        }
    }

    @Test func aUsedPageStartsANewSignIn() async throws {
        try await Lab.run { lab in
            let start = "http://127.0.0.1:1/start"
            _ = try await lab.createApplication([
                "name": "App", "clientID": "app", "clientSecret": "secret", "signInURL": .string(start),
            ])
            #expect(try await lab.send("GET", Self.query()).text.contains("already") == false)
            #expect(try await lab.post(form: ["user": alice], to: Self.query()).redirect["code"] != nil)
            #expect(try await lab.send("GET", Self.query()).text.contains("You already signed in from this page"))

            // Back on the same page, Bob is picked with other groups.
            let again = try await lab.send(
                "POST", Self.query(), headers: ["Content-Type": "application/x-www-form-urlencoded"],
                body: "user=\(bob)&customGroups=1&groups%5B%5D=Support")
            #expect(again.status == 303)
            #expect(again.headers.first(name: "Location") == start)
            let cookie = again.headers.first(name: "Set-Cookie")?.split(separator: ";").first.map(String.init) ?? ""
            #expect(cookie.hasPrefix("\(OIDCRoutes.restartCookie)="))

            // Another application's request doesn't use the choice up.
            let other = Self.query(["client_id": "other", "state": "other"])
            #expect(try await lab.send("GET", other, headers: ["Cookie": cookie]).status == 200)

            let fresh = Self.query(["state": "fresh"])
            let signedIn = try await lab.send("GET", fresh, headers: ["Cookie": cookie])
            #expect(signedIn.redirect["state"] == "fresh")
            let tokens = try await Self.redeem(signedIn.redirect["code"], lab)
            let claims = try await Self.verified(tokens.json["id_token"]?.string, lab)
            #expect(claims?["sub"]?.string == bob)
            #expect(claims?["groups"] == ["Support"])

            // Once only: the next request shows the page again.
            let next = Self.query(["state": "next"])
            #expect(try await lab.send("GET", next, headers: ["Cookie": cookie]).status == 200)
        }
    }

    @Test func aUsedPageWithoutASignInAddressOnlyWarns() async throws {
        try await Lab.run { lab in
            _ = try await lab.createApplication(["name": "App", "clientID": "app"])
            _ = try await lab.post(form: ["user": alice], to: Self.query())
            #expect(try await lab.send("GET", Self.query()).text.contains("This page was used already"))
            // Sending a used state is a test of the application too.
            let replayed = try await lab.post(form: ["user": bob], to: Self.query())
            #expect(replayed.redirect["state"] == "a+b c")
            #expect(replayed.redirect["code"] != nil)

            let refused = try await lab.api(
                "POST", "applications", ["name": "Bad", "signInURL": "javascript:alert(1)"])
            #expect(refused.status == 400)
        }
    }

    @Test func aRegisteredApplicationKeepsToItsRedirectURIs() async throws {
        try await Lab.run { lab in
            _ = try await lab.createApplication([
                "name": "App", "clientID": "app", "redirectURIs": ["https://app.example.com/callback"],
            ])
            let refused = try await lab.send("GET", Self.query())
            #expect(refused.status == 400)
            #expect(refused.headers.first(name: "Location") == nil)
            // Neither may a URL that would run as a script in our own page.
            let script = try await lab.send(
                "GET", Self.query(["client_id": "unregistered", "redirect_uri": "javascript:alert(1)"]))
            #expect(script.status == 400)
        }
    }

    @Test func namesAreEscapedOnTheSignInPage() async throws {
        try await Lab.run { lab in
            try await lab.api("PUT", "users/\(alice)", ["givenName": "<script>alert(1)</script>"])
            let page = try await lab.send("GET", Self.query(["client_id": "\"><img src=x>"]))
            #expect(!page.text.contains("<script>alert"))
            #expect(!page.text.contains("<img src=x>"))
        }
    }

    @Test func aReplacedKeyStillVerifiesOldTokens() async throws {
        try await Lab.run { lab in
            func token() async throws -> String? {
                let answer = try await lab.post(form: ["user": alice], to: Self.query())
                return try await Self.redeem(answer.redirect["code"], lab).json["id_token"]?.string
            }
            let before = try await token()
            try await lab.api("POST", "keys/rotate")
            let after = try await token()
            #expect(before?.split(separator: ".").first != after?.split(separator: ".").first)
            #expect(try await Self.verified(before, lab) != nil)
            #expect(try await Self.verified(after, lab) != nil)
        }
    }
}
