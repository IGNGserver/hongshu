import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct HubOrigin: Equatable, Sendable {
    let value: String
    let local: Bool

    init(_ input: String) throws {
        let address = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty, address.utf8.count <= 1024,
              !address.contains(where: { $0.isWhitespace || $0 == "\\" || $0 == "%" }),
              !address.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              var parts = URLComponents(string: address),
              let scheme = parts.scheme?.lowercased(), let host = parts.host?.lowercased(),
              !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, ["", "/"].contains(parts.percentEncodedPath),
              !address.trimmingCharacters(in: CharacterSet(charactersIn: "/")).hasSuffix(":"),
              (1...65535).contains(parts.port ?? 443) else { throw HubError.invalidOrigin }
        #if DEBUG && targetEnvironment(simulator)
        let loopback = scheme == "http" && host == "127.0.0.1" && parts.port != nil
        guard scheme == "https" || loopback else { throw HubError.invalidOrigin }
        #else
        guard scheme == "https" else { throw HubError.invalidOrigin }
        #endif
        parts.scheme = scheme
        parts.host = host
        parts.path = ""
        if scheme == "https", parts.port == 443 { parts.port = nil }
        guard let url = parts.url, url.host?.isEmpty == false else { throw HubError.invalidOrigin }
        value = url.absoluteString
        let octets = host.split(separator: ".").compactMap { UInt8($0) }
        local = host.hasSuffix(".local") || !host.contains(".") ||
            (octets.count == 4 && (octets[0] == 10 || (octets[0] == 192 && octets[1] == 168) ||
                              (octets[0] == 172 && (16...31).contains(octets[1]))))
    }

    func request(path: String, parameters: [String: String] = [:], token: String? = nil,
                 body: Data? = nil, socket: Bool = false) throws -> URLRequest {
        guard var components = URLComponents(string: value) else { throw HubError.invalidOrigin }
        components.path = path
        if socket { components.scheme = components.scheme == "https" ? "wss" : "ws" }
        if !parameters.isEmpty {
            components.queryItems = parameters.sorted(by: { $0.key < $1.key })
                .map { URLQueryItem(name: $0.key, value: $0.value) }
            // Go parses a literal plus as a space (notably on international phone numbers).
            components.percentEncodedQuery = components.percentEncodedQuery?
                .replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url else { throw HubError.invalidOrigin }
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        request.setValue(value, forHTTPHeaderField: "Origin")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token {
            guard !token.isEmpty, !token.contains(where: { $0.isWhitespace || $0.isNewline }) else {
                throw HubError.invalidResponse
            }
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if path == "/api/logout" { request.timeoutInterval = 5 }
        return request
    }

    static func acceptsInboxLink(_ url: URL) -> Bool {
        url.absoluteString.lowercased() == "hongshu://inbox"
    }
}
