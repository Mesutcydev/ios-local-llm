import Foundation

// MARK: - JSON-RPC 2.0 Identifier

public enum JSONRPCID: Codable, Equatable, Hashable, Sendable {
    case int(Int64)
    case string(String)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let intValue = try? container.decode(Int64.self) {
            self = .int(intValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "JSON-RPC id must be an integer or string"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .int(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        }
    }

    public var asProgressToken: MCPProgressToken {
        switch self {
        case .int(let value): return .int(value)
        case .string(let value): return .string(value)
        }
    }
}

// MARK: - JSON-RPC 2.0 Error

public enum JSONRPCErrorCode {
    public static let parseError = -32700
    public static let invalidRequest = -32600
    public static let methodNotFound = -32601
    public static let invalidParams = -32602
    public static let internalError = -32603

    // MCP-aligned application error codes
    public static let userRejected = -32000
    public static let requestCancelled = -32001
    public static let resourceNotFound = -32002
}

public struct JSONRPCError: Codable, Equatable, Hashable, Error, LocalizedError, Sendable {
    public let code: Int
    public let message: String
    public let data: MCPJSONValue?

    public init(code: Int, message: String, data: MCPJSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }

    public var errorDescription: String? {
        "MCP error (\(code)): \(message)"
    }
}

// MARK: - JSON-RPC 2.0 Messages

public struct JSONRPCRequest: Codable, Equatable, Sendable {
    public let jsonrpc: String
    public let id: JSONRPCID
    public let method: String
    public let params: MCPJSONValue?

    public init(id: JSONRPCID, method: String, params: MCPJSONValue? = nil) {
        self.jsonrpc = "2.0"
        self.id = id
        self.method = method
        self.params = params
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(String.self, forKey: .jsonrpc)
        guard version == "2.0" else {
            throw DecodingError.dataCorruptedError(
                forKey: .jsonrpc,
                in: container,
                debugDescription: "Expected jsonrpc '2.0', got '\(version)'"
            )
        }
        self.jsonrpc = version
        self.id = try container.decode(JSONRPCID.self, forKey: .id)
        self.method = try container.decode(String.self, forKey: .method)
        self.params = try container.decodeIfPresent(MCPJSONValue.self, forKey: .params)
    }
}

public struct JSONRPCNotification: Codable, Equatable, Sendable {
    public let jsonrpc: String
    public let method: String
    public let params: MCPJSONValue?

    public init(method: String, params: MCPJSONValue? = nil) {
        self.jsonrpc = "2.0"
        self.method = method
        self.params = params
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(String.self, forKey: .jsonrpc)
        guard version == "2.0" else {
            throw DecodingError.dataCorruptedError(
                forKey: .jsonrpc,
                in: container,
                debugDescription: "Expected jsonrpc '2.0', got '\(version)'"
            )
        }
        self.jsonrpc = version
        self.method = try container.decode(String.self, forKey: .method)
        self.params = try container.decodeIfPresent(MCPJSONValue.self, forKey: .params)
    }
}

public struct JSONRPCResponse: Codable, Equatable, Sendable {
    public let jsonrpc: String
    public let id: JSONRPCID?
    public let result: MCPJSONValue?
    public let error: JSONRPCError?

    public init(id: JSONRPCID?, result: MCPJSONValue) {
        self.jsonrpc = "2.0"
        self.id = id
        self.result = result
        self.error = nil
    }

    public init(id: JSONRPCID?, error: JSONRPCError) {
        self.jsonrpc = "2.0"
        self.id = id
        self.result = nil
        self.error = error
    }

    public init(id: JSONRPCID?, result: MCPJSONValue?, error: JSONRPCError?) {
        self.jsonrpc = "2.0"
        self.id = id
        self.result = result
        self.error = error
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(String.self, forKey: .jsonrpc)
        guard version == "2.0" else {
            throw DecodingError.dataCorruptedError(
                forKey: .jsonrpc,
                in: container,
                debugDescription: "Expected jsonrpc '2.0', got '\(version)'"
            )
        }
        let hasResult = container.contains(.result)
        let hasError = container.contains(.error)
        guard hasResult != hasError else {
            throw DecodingError.dataCorruptedError(
                forKey: hasResult ? .error : .result,
                in: container,
                debugDescription: "JSON-RPC response must contain exactly one of 'result' or 'error'"
            )
        }
        self.jsonrpc = version
        self.id = try container.decodeIfPresent(JSONRPCID.self, forKey: .id)
        if hasResult {
            self.result = (try container.decodeIfPresent(MCPJSONValue.self, forKey: .result)) ?? .null
            self.error = nil
        } else {
            self.result = nil
            self.error = try container.decode(JSONRPCError.self, forKey: .error)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(jsonrpc, forKey: .jsonrpc)
        if let id {
            try container.encode(id, forKey: .id)
        } else {
            try container.encodeNil(forKey: .id)
        }
        if let error {
            try container.encode(error, forKey: .error)
        } else {
            try container.encode(result ?? .object([:]), forKey: .result)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case jsonrpc, id, result, error
    }
}

public enum JSONRPCMessage: Equatable, Sendable {
    case request(JSONRPCRequest)
    case notification(JSONRPCNotification)
    case response(JSONRPCResponse)

    public static let maxBatchSize = 64

    /// Decodes a single JSON-RPC object or a JSON-RPC batch array.
    public static func decodePayload(_ data: Data) throws -> [JSONRPCMessage] {
        let trimmed = data.drop(while: { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D })
        guard let first = trimmed.first else {
            throw JSONRPCError(code: JSONRPCErrorCode.parseError, message: "Empty JSON-RPC payload")
        }
        let decoder = JSONDecoder()
        if first == 0x5B { // '[' batch array
            let items = try decoder.decode([MCPJSONValue].self, from: data)
            guard !items.isEmpty else {
                throw JSONRPCError(code: JSONRPCErrorCode.invalidRequest, message: "Empty JSON-RPC batch")
            }
            guard items.count <= maxBatchSize else {
                throw JSONRPCError(
                    code: JSONRPCErrorCode.invalidRequest,
                    message: "JSON-RPC batch size exceeds limit of \(maxBatchSize) items"
                )
            }
            return try items.map(decodeSingle(from:))
        }
        let value = try decoder.decode(MCPJSONValue.self, from: data)
        return [try decodeSingle(from: value)]
    }

    private static func decodeSingle(from value: MCPJSONValue) throws -> JSONRPCMessage {
        guard case .object(let dict) = value,
              dict["jsonrpc"]?.stringValue == "2.0" else {
            throw JSONRPCError(code: JSONRPCErrorCode.invalidRequest, message: "Invalid JSON-RPC 2.0 envelope")
        }
        let method = dict["method"]?.stringValue
        let idValue = dict["id"]
        let hasIDKey = idValue != nil
        let hasNullID = idValue?.isNull == true
        let hasResult = dict.keys.contains("result")
        let hasError = dict.keys.contains("error")

        if let method {
            if hasNullID {
                throw JSONRPCError(code: JSONRPCErrorCode.invalidRequest, message: "JSON-RPC request or notification must not use null id")
            }
            if hasIDKey {
                guard let id = decodeID(from: idValue!) else {
                    throw JSONRPCError(code: JSONRPCErrorCode.invalidRequest, message: "JSON-RPC id must be an integer or string")
                }
                return .request(JSONRPCRequest(id: id, method: method, params: dict["params"]))
            }
            return .notification(JSONRPCNotification(method: method, params: dict["params"]))
        }

        guard hasResult != hasError else {
            throw JSONRPCError(code: JSONRPCErrorCode.invalidRequest, message: "JSON-RPC response must contain exactly one of 'result' or 'error'")
        }
        let id: JSONRPCID?
        if let idValue, !idValue.isNull {
            guard let parsed = decodeID(from: idValue) else {
                throw JSONRPCError(code: JSONRPCErrorCode.invalidRequest, message: "JSON-RPC id must be an integer or string")
            }
            id = parsed
        } else {
            id = nil
        }

        if hasResult {
            return .response(JSONRPCResponse(id: id, result: dict["result"] ?? .null))
        } else {
            guard case .object(let errDict) = dict["error"],
                  let code64 = errDict["code"]?.intValue,
                  let code = Int(exactly: code64),
                  let message = errDict["message"]?.stringValue else {
                throw JSONRPCError(code: JSONRPCErrorCode.invalidRequest, message: "Invalid JSON-RPC error object")
            }
            return .response(JSONRPCResponse(id: id, error: JSONRPCError(code: code, message: message, data: errDict["data"])))
        }
    }

    private static func decodeID(from value: MCPJSONValue) -> JSONRPCID? {
        switch value {
        case .int(let intValue):
            return .int(intValue)
        case .string(let stringValue):
            return .string(stringValue)
        default:
            return nil
        }
    }

    public func encode() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        switch self {
        case .request(let request):
            return try encoder.encode(request)
        case .notification(let notification):
            return try encoder.encode(notification)
        case .response(let response):
            return try encoder.encode(response)
        }
    }
}
