import Foundation

enum SourceHTTP {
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

    static func error(forStatusCode statusCode: Int) -> SourceError? {
        switch statusCode {
        case 200..<300: return nil
        case 401, 403: return .invalidCredentials
        default: return .serverError(statusCode: statusCode)
        }
    }
}

enum ServerAddress {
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

struct Lossy<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}

extension Lossy: Sendable where Value: Sendable {}
