import Foundation

/// Expands opt-in V2 wire ID tables (`compactIds=1` / `acceptCompactIds: true`)
/// matching `packages/contracts/src/orchestrationV2IdTable.ts`.
public enum OrchestrationV2IdTable {
    public enum Container: Sendable {
        /// Records sit under a named top-level object key (e.g. `"projection"`).
        case key(String)
        /// Records sit directly at the top level of the payload (e.g. history pages).
        case root
        /// Stream envelope: expands `"projection"` only when `kind == "snapshot"`.
        case threadStreamItem
    }

    /// Expands `ids` table indices into a new `JSONValue` without `"ids"` when a
    /// top-level `"ids"` array is present; returns `value` unchanged otherwise.
    public static func expand(_ value: JSONValue, container: Container) -> JSONValue {
        guard case var .object(root) = value,
              case let .array(ids)? = root["ids"] else {
            return value
        }
        root.removeValue(forKey: "ids")
        switch container {
        case .root:
            return .object(expandContainer(root, ids: ids))
        case let .key(name):
            if case let .object(target)? = root[name] {
                root[name] = .object(expandContainer(target, ids: ids))
            }
            return .object(root)
        case .threadStreamItem:
            if root["kind"]?.stringValue == "snapshot",
               case let .object(target)? = root["projection"] {
                root["projection"] = .object(expandContainer(target, ids: ids))
            }
            return .object(root)
        }
    }

    private static func isIdKey(_ key: String) -> Bool {
        key == "id" || key.hasSuffix("Id")
    }

    private static func isIdListKey(_ key: String) -> Bool {
        key.hasSuffix("Ids")
    }

    private static func lookup(_ value: JSONValue, ids: [JSONValue]) -> JSONValue {
        guard let index = value.v2Int, index >= 0, index < ids.count else {
            return value
        }
        return ids[index]
    }

    private static func expandContainer(_ container: [String: JSONValue], ids: [JSONValue]) -> [String: JSONValue] {
        var out = container
        for (key, value) in container {
            switch value {
            case let .array(elements):
                out[key] = .array(elements.map { element in
                    if case let .object(record) = element {
                        return .object(expandRecord(record, ids: ids))
                    }
                    return element
                })
            case let .object(record):
                out[key] = .object(expandRecord(record, ids: ids))
            default:
                break
            }
        }
        return out
    }

    private static func expandRecord(_ record: [String: JSONValue], ids: [JSONValue]) -> [String: JSONValue] {
        var out = record
        for (key, value) in record {
            if isIdKey(key) {
                out[key] = lookup(value, ids: ids)
            } else if isIdListKey(key), case let .array(entries) = value {
                out[key] = .array(entries.map { lookup($0, ids: ids) })
            } else if key == "item", case let .object(nested) = value {
                out[key] = .object(expandRecord(nested, ids: ids))
            }
        }
        return out
    }
}
