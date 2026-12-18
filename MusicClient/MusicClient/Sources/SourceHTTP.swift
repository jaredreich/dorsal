import Foundation

/// Shared HTTP plumbing for sources: performs a request and maps transport and
/// status failures into `SourceError`.
enum SourceHTTP {
    /// Performs `request` and returns the body of a 2xx response.
    static func data(for request: URLRequest, session: URLSession = .shared) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw SourceError.serverUnreachable
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SourceError.serverUnreachable
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw SourceError.unexpectedResponse
        }
        if let error = error(forStatusCode: httpResponse.statusCode) {
            throw error
        }
        return data
    }

    /// The error for a non-success HTTP status, or nil for 2xx.
    static func error(forStatusCode statusCode: Int) -> SourceError? {
        switch statusCode {
        case 200..<300: return nil
        case 401, 403: return .invalidCredentials
        default: return .serverError(statusCode: statusCode)
        }
    }
}

/// Normalizes what a user types as a server address.
enum ServerAddress {
    /// Trims whitespace, assumes `http://` when no scheme is given (self-hosted
    /// servers usually run on the LAN without TLS), drops trailing slashes, and
    /// requires an http(s) URL with a host. Returns nil when the input can't be
    /// a server address.
    static func normalize(_ input: String) -> String? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        if !text.contains("://") {
            text = "http://" + text
        }
        while text.hasSuffix("/") {
            text.removeLast()
        }

        guard let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.query == nil, components.fragment == nil else {
            return nil
        }
        return text
    }
}

/// Decodes `Value` or records nil, so one bad element can't fail a whole
/// array. Shared by the sources' lenient DTOs.
struct Lossy<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}

extension Lossy: Sendable where Value: Sendable {}
