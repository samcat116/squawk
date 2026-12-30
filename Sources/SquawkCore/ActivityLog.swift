import Foundation

/// What went over the wire, so that a failing integration can be read instead of guessed at.
struct Activity: Codable, Sendable, Identifiable {
    enum Kind: String, Codable, Sendable { case oidc, scim, ssf }

    var id: Int = 0
    var time = Date()
    var kind: Kind
    var title: String
    var ok: Bool
    var application: String?
    /// Such as `POST https://app.example.com/scim/v2/Users`.
    var request: String?
    var status: Int?
    var sent: JSONValue?
    var received: JSONValue?
    var note: String?
    /// The signed token and its stream, so that the same event can be sent again.
    var token: String?
    var streamID: String?
}

actor ActivityLog {
    private var entries: [Activity] = []
    private var lastID = 0

    @discardableResult
    func add(_ activity: Activity) -> Activity {
        lastID += 1
        var activity = activity
        activity.id = lastID
        entries.append(activity)
        if entries.count > 500 { entries.removeFirst(entries.count - 500) }
        return activity
    }

    func entries(after id: Int) -> [Activity] { entries.filter { $0.id > id } }
    func entry(_ id: Int) -> Activity? { entries.first { $0.id == id } }
    func clear() { entries = [] }
}
