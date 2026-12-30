/// The people a new directory starts with, and made-up ones for when more are needed.
enum SampleData {
    static let domain = "example.com"

    static func directory() -> Directory {
        // The same IDs every time, so that a reset or a new installation gives an
        // application the people it already knows.
        func user(_ number: Int, _ given: String, _ family: String, active: Bool = true) -> User {
            User(
                id: "00000000-0000-4000-8000-00000000000\(number)", username: given.lowercased(), givenName: given,
                familyName: family,
                email: "\(given.lowercased())@\(domain)", active: active)
        }
        let alice = user(1, "Alice", "Moreau")
        let bob = user(2, "Bob", "Okafor")
        let carol = user(3, "Carol", "Lindqvist")
        let dave = user(4, "Dave", "Tanaka")
        let erin = user(5, "Erin", "Castillo")
        let frank = user(6, "Frank", "Novak", active: false)

        var directory = Directory()
        directory.users = [alice, bob, carol, dave, erin, frank]
        directory.groups = [
            Group(id: "00000000-0000-4000-9000-000000000001", name: "Admins", memberIDs: [alice.id]),
            Group(
                id: "00000000-0000-4000-9000-000000000002", name: "Engineering",
                memberIDs: [alice.id, bob.id, frank.id]),
            Group(id: "00000000-0000-4000-9000-000000000003", name: "Support", memberIDs: [carol.id]),
            Group(id: "00000000-0000-4000-9000-000000000004", name: "Contractors", memberIDs: [dave.id, bob.id]),
        ]
        return directory
    }

    private static let givenNames = [
        "Amara", "Benedikt", "Chiara", "Dmitri", "Elif", "Farah", "Gideon", "Hana", "Isaac", "Jun", "Katya",
        "Luis", "Mina", "Noor", "Oskar", "Priya", "Quentin", "Rosa", "Sanjay", "Tove", "Umar", "Vera", "Wei",
        "Ximena", "Yusuf", "Zofia",
    ]
    private static let familyNames = [
        "Abebe", "Bauer", "Cho", "Diaz", "Eriksen", "Fontaine", "Garg", "Haddad", "Ito", "Jensen", "Kowalski",
        "Larsen", "Mbeki", "Nakamura", "Osei", "Petrov", "Quinn", "Rossi", "Silva", "Tran", "Ueda", "Vargas",
        "Weiss", "Xu", "Yilmaz", "Zhang",
    ]

    static func randomUser(avoiding taken: Set<String>) -> User {
        let given = givenNames.randomElement() ?? "Sam"
        let family = familyNames.randomElement() ?? "Doe"
        let base = "\(given).\(family)".lowercased()
        var username = base
        var number = 2
        while taken.contains(username) {
            username = "\(base)\(number)"
            number += 1
        }
        return User(username: username, givenName: given, familyName: family, email: "\(username)@\(domain)")
    }
}
