import Foundation
import Vapor

/// The pages that people see while signing in. They work without JavaScript.
enum Pages {
    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    static func message(title: String, text: String) -> String {
        page(
            title: title,
            body: "<header class=\"signin-head\"><h1>\(escape(title))</h1><p>\(escape(text))</p></header>")
    }

    static func signIn(
        directory: Directory, request: OIDCRoutes.AuthorizationRequest, query: String, isUsed: Bool,
        currentUserID: String?
    ) -> String {
        let application = directory.application(clientID: request.clientID)
        let hint = request.loginHint?.lowercased()
        // Whoever the application or the last sign-in points at comes first.
        let users = directory.users.enumerated().sorted { first, second in
            func rank(_ user: User) -> Int {
                if let hint, [user.username.lowercased(), user.email.lowercased()].contains(hint) { return 0 }
                return user.id == currentUserID ? 1 : 2
            }
            return (rank(first.element), first.offset) < (rank(second.element), second.offset)
        }.map(\.element)

        let rows = users.map { user in
            let groups = directory.groupNames(of: user.id).map { "<span class=\"chip\">\(escape($0))</span>" }
            let tags =
                (user.active ? "" : "<span class=\"tag off\">Disabled</span>")
                + (user.id == currentUserID ? "<span class=\"tag\">Last used</span>" : "")
            return """
                <li><button class="person" name="user" value="\(escape(user.id))" data-search="\(escape(
                    "\(user.displayName) \(user.username) \(user.email) \(directory.groupNames(of: user.id).joined(separator: " "))".lowercased()))">
                <span class="avatar" style="--hue:\(hue(user.id))">\(escape(initials(user)))</span>
                <span class="who"><b>\(escape(user.displayName))</b>\(tags)<small>\(escape(user.email.isEmpty ? user.username : user.email))</small></span>
                <span class="chips">\(groups.joined())</span></button></li>
                """
        }
        let groupBoxes = directory.groups.map {
            "<label class=\"check\"><input type=\"checkbox\" name=\"groups[]\" value=\"\(escape($0.name))\"> \(escape($0.name))</label>"
        }
        let faults: [(TokenFault, String)] = [
            (.badSignature, "Bad signature"), (.unknownKey, "Signed with an unknown key"),
            (.wrongIssuer, "Wrong issuer"), (.wrongAudience, "Wrong audience"), (.expired, "Expired"),
            (.wrongNonce, "Wrong nonce"),
        ]
        let options = faults.map { "<option value=\"\($0.0.rawValue)\">\($0.1)</option>" }.joined()
        let name = application?.name ?? request.clientID
        let notice =
            !isUsed
            ? ""
            : application?.signInURL == nil
                ? "<p class=\"notice\">This page was used already, and most applications accept each sign-in only once. Start again from \(escape(name)), or add its sign-in address in Squawk to switch people from here.</p>"
                : "<p class=\"notice\">You already signed in from this page. Picking somebody starts a new sign-in.</p>"

        return page(
            title: "Sign in to \(name)",
            body: """
                <header class="signin-head">
                <h1>Sign in to \(escape(name))</h1>
                <p>Pick anybody. There are no passwords here.</p>
                </header>
                \(notice)
                <form method="post" action="/authorize?\(escape(query))">
                <input id="filter" class="field" type="search" placeholder="Filter people" aria-label="Filter people" autocomplete="off" hidden>
                <ul class="people">\(rows.joined())</ul>
                <p class="empty" id="nobody" hidden>Nobody matches.</p>
                <div class="signin-actions">
                <button name="action" value="new" class="button">Sign in as a new person</button>
                <button name="action" value="deny" class="button quiet">Deny the sign-in</button>
                </div>
                <details class="tweaks"><summary>Change the ID token first</summary>
                <fieldset><legend><label class="check"><input type="checkbox" name="customGroups" value="1"> Use these groups for this sign-in only</label></legend>
                <div class="checks">\(groupBoxes.isEmpty ? "There are no groups." : groupBoxes.joined())</div></fieldset>
                <label class="stack">Something wrong with it
                <select class="field" name="fault"><option value="">Nothing, a good token</option>\(options)</select></label>
                </details>
                </form>
                <script src="/signin.js"></script>
                """)
    }

    static func initials(_ user: User) -> String {
        let letters = [user.givenName, user.familyName].compactMap(\.first)
        return letters.isEmpty ? String(user.username.prefix(1)).uppercased() : String(letters)
    }

    /// The same color for a person here and in the console (`hue` in app.js).
    static func hue(_ id: String) -> Int {
        id.unicodeScalars.reduce(7) { ($0 * 31 + Int($1.value)) % 360 } * 137 % 360
    }

    private static func page(title: String, body: String) -> String {
        """
        <!doctype html>
        <html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(escape(title))</title><link rel="stylesheet" href="/style.css"><link rel="icon" href="/icon.svg" type="image/svg+xml"></head>
        <body class="signin"><main><a class="brand" href="/"><img src="/icon.svg" alt="" width="22" height="22"> Squawk</a>
        \(body)
        </main></body></html>
        """
    }
}

/// The console: a few files, served as they are.
struct WebRoutes: RouteCollection {
    private static let files = [
        "index.html": "text/html; charset=utf-8", "style.css": "text/css; charset=utf-8",
        "app.js": "text/javascript; charset=utf-8", "signin.js": "text/javascript; charset=utf-8",
        "icon.svg": "image/svg+xml",
    ]

    func boot(routes: any RoutesBuilder) throws {
        routes.get { _ in try Self.file("index.html") }
        for name in Self.files.keys { routes.get(.constant(name)) { _ in try Self.file(name) } }
        routes.get("health") { _ in "ok" }
    }

    private static func file(_ name: String) throws -> Response {
        guard let type = files[name], let folder = Bundle.module.url(forResource: "Web", withExtension: nil) else {
            throw Abort(.notFound)
        }
        let data = try Data(contentsOf: folder.appendingPathComponent(name))
        return Response(headers: ["Content-Type": type, "Cache-Control": "no-cache"], body: .init(data: data))
    }
}
