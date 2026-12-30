import Foundation

/// The directory as SCIM 2.0 resources, and what has to be sent to make an
/// application match it.
enum SCIMResources {
    static let userSchema = "urn:ietf:params:scim:schemas:core:2.0:User"
    static let groupSchema = "urn:ietf:params:scim:schemas:core:2.0:Group"
    static let patchSchema = "urn:ietf:params:scim:api:messages:2.0:PatchOp"

    enum Change: Sendable, Equatable {
        case create(JSONValue)
        case update(SCIMLink, JSONValue)
        case delete(SCIMLink)
    }

    static func user(_ user: User) -> JSONValue {
        var resource: [String: JSONValue] = [
            "schemas": [.string(userSchema)],
            "externalId": .string(user.id),
            "userName": .string(user.username),
            "displayName": .string(user.displayName),
            "active": .bool(user.active),
        ]
        var name: [String: JSONValue] = ["formatted": .string(user.displayName)]
        if !user.givenName.isEmpty { name["givenName"] = .string(user.givenName) }
        if !user.familyName.isEmpty { name["familyName"] = .string(user.familyName) }
        resource["name"] = .object(name)
        if !user.email.isEmpty {
            resource["emails"] = [["value": .string(user.email), "type": "work", "primary": true]]
        }
        return .object(resource.overlaid(with: user.scimAttributes))
    }

    /// Members carry the IDs that the application gave them. One it doesn't have yet
    /// can't be named, so it stands in under a name of ours that never matches.
    static func group(_ group: Group, links: SCIMLinks, provisioned: Set<String>) -> JSONValue {
        let members: [JSONValue] = group.memberIDs.filter(provisioned.contains).map { id in
            ["value": .string(links.users[id]?.remoteID ?? "missing:\(id)")]
        }
        return [
            "schemas": [.string(groupSchema)],
            "externalId": .string(group.id),
            "displayName": .string(group.name),
            "members": .array(members),
        ]
    }

    /// Who and what the application should have.
    static func scope(of application: Application, in directory: Directory) -> (users: [User], groups: [Group]) {
        guard let chosen = application.scim.groupIDs else { return (directory.users, directory.groups) }
        let groups = directory.groups.filter { chosen.contains($0.id) }
        let members = Set(groups.flatMap(\.memberIDs))
        return (directory.users.filter { members.contains($0.id) }, groups)
    }

    static func userChanges(for application: Application, in directory: Directory) -> [(id: String, change: Change)] {
        let links = directory.scimLinks[application.id] ?? SCIMLinks()
        let wanted = scope(of: application, in: directory).users.map { ($0.id, user($0)) }
        return changes(wanted: wanted, links: links.users)
    }

    static func groupChanges(for application: Application, in directory: Directory) -> [(id: String, change: Change)] {
        let links = directory.scimLinks[application.id] ?? SCIMLinks()
        let scope = scope(of: application, in: directory)
        let people = Set(scope.users.map(\.id))
        let wanted = scope.groups.map { ($0.id, group($0, links: links, provisioned: people)) }
        return changes(wanted: wanted, links: links.groups)
    }

    private static func changes(
        wanted: [(String, JSONValue)], links: [String: SCIMLink]
    ) -> [(id: String, change: Change)] {
        var result: [(id: String, change: Change)] = []
        for (id, resource) in wanted {
            guard let link = links[id] else {
                result.append((id, .create(resource)))
                continue
            }
            if link.sent != resource { result.append((id, .update(link, resource))) }
        }
        let ids = Set(wanted.map(\.0))
        for (id, link) in links.sorted(by: { $0.key < $1.key }) where !ids.contains(id) {
            result.append((id, .delete(link)))
        }
        return result
    }

    /// The PATCH that turns one resource into the other. Members are added and
    /// removed one by one, the way that Okta and Entra do it.
    static func patch(from old: JSONValue, to new: JSONValue) -> JSONValue {
        let old = old.object ?? [:]
        let new = new.object ?? [:]
        var operations: [JSONValue] = []
        let replaced = new.filter { $0.key != "members" && old[$0.key] != $0.value }
        if !replaced.isEmpty { operations.append(["op": "replace", "value": .object(replaced)]) }
        for key in old.keys.sorted() where new[key] == nil {
            operations.append(["op": "remove", "path": .string(key)])
        }
        let before = memberIDs(old["members"])
        let after = memberIDs(new["members"])
        let added = after.filter { !before.contains($0) }
        if !added.isEmpty {
            operations.append([
                "op": "add", "path": "members", "value": .array(added.map { ["value": .string($0)] }),
            ])
        }
        for id in before where !after.contains(id) {
            operations.append(["op": "remove", "path": .string("members[value eq \"\(id)\"]")])
        }
        return ["schemas": [.string(patchSchema)], "Operations": .array(operations)]
    }

    private static func memberIDs(_ members: JSONValue?) -> [String] {
        members?.array?.compactMap { $0["value"]?.string } ?? []
    }
}
