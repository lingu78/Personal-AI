import Foundation

/// Validates and normalizes tool arguments against a (subset of) JSON Schema.
///
/// Local models often send `"5"` for an integer or `"true"` for a boolean; those are coerced.
/// Missing required fields, unknown types and enum violations are reported so the model can retry.
public enum ArgumentValidator {
    public static func validate(_ arguments: [String: JSON], schema: JSON) throws -> [String: JSON] {
        var errors: [String] = []
        var normalized = arguments
        let properties = schema["properties"]?.objectValue ?? [:]
        let required = schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? []

        for key in required where arguments[key] == nil || arguments[key]?.isNull == true {
            errors.append("missing required argument `\(key)`")
        }
        for (key, value) in arguments {
            guard let propertySchema = properties[key] else {
                // Unknown keys are dropped rather than rejected: models sometimes add extras.
                normalized.removeValue(forKey: key)
                continue
            }
            switch coerce(value, to: propertySchema, path: key) {
            case .success(let coerced): normalized[key] = coerced
            case .failure(let message): errors.append(message.text)
            }
        }
        if !errors.isEmpty {
            throw ToolError.invalidArguments(errors.sorted().joined(separator: "; "))
        }
        return normalized
    }

    struct Message: Error { let text: String }

    static func coerce(_ value: JSON, to schema: JSON, path: String) -> Result<JSON, Message> {
        if value.isNull, schema["type"]?.stringValue != "null" {
            return .success(value)  // optional field explicitly null; treated as absent by tools
        }
        let type = schema["type"]?.stringValue
        var result: JSON
        switch type {
        case "string":
            switch value {
            case .string: result = value
            case .int(let int): result = .string(String(int))
            case .double(let double): result = .string(String(double))
            case .bool(let bool): result = .string(String(bool))
            default: return .failure(Message(text: "`\(path)` must be a string"))
            }
        case "integer":
            guard let int = value.intValue else { return .failure(Message(text: "`\(path)` must be an integer")) }
            if let minimum = schema["minimum"]?.intValue, int < minimum {
                return .failure(Message(text: "`\(path)` must be ≥ \(minimum)"))
            }
            if let maximum = schema["maximum"]?.intValue, int > maximum {
                return .failure(Message(text: "`\(path)` must be ≤ \(maximum)"))
            }
            result = .int(int)
        case "number":
            guard let double = value.doubleValue else { return .failure(Message(text: "`\(path)` must be a number")) }
            result = .double(double)
        case "boolean":
            guard let bool = value.boolValue else { return .failure(Message(text: "`\(path)` must be true or false")) }
            result = .bool(bool)
        case "array":
            var items = value.arrayValue
            if items == nil, case .string(let text) = value, let parsed = JSON.parse(text)?.arrayValue {
                items = parsed
            }
            guard let items else { return .failure(Message(text: "`\(path)` must be an array")) }
            if let itemSchema = schema["items"] {
                var coerced: [JSON] = []
                for (index, item) in items.enumerated() {
                    switch coerce(item, to: itemSchema, path: "\(path)[\(index)]") {
                    case .success(let value): coerced.append(value)
                    case .failure(let message): return .failure(message)
                    }
                }
                result = .array(coerced)
            } else {
                result = .array(items)
            }
        case "object":
            var object = value.objectValue
            if object == nil, case .string(let text) = value, let parsed = JSON.parse(text)?.objectValue {
                object = parsed
            }
            guard let object else { return .failure(Message(text: "`\(path)` must be an object")) }
            result = .object(object)
        default:
            result = value
        }
        if let allowed = schema["enum"]?.arrayValue, !allowed.contains(result) {
            let options = allowed.map(\.compactString).joined(separator: ", ")
            return .failure(Message(text: "`\(path)` must be one of \(options)"))
        }
        return .success(result)
    }
}

extension Dictionary where Key == String, Value == JSON {
    func string(_ key: String) -> String? {
        guard let value = self[key], !value.isNull else { return nil }
        return value.stringValue
    }

    func int(_ key: String) -> Int? {
        guard let value = self[key], !value.isNull else { return nil }
        return value.intValue
    }

    func bool(_ key: String) -> Bool? {
        guard let value = self[key], !value.isNull else { return nil }
        return value.boolValue
    }
}
