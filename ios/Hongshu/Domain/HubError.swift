import Foundation

func coreText(_ key: String) -> String {
    NSLocalizedString(key, tableName: "Core", comment: "")
}

// Keep server payloads, URLs, system error descriptions and SMS out of user-visible errors.
enum HubError: String, LocalizedError, Sendable {
    case invalidOrigin, invalidName, invalidPassword, unsupportedViewer
    case unauthorized, forbidden, wrongOrigin, rateLimited, unavailable
    case offline, localNetwork, trust, redirect, invalidResponse
    case epochChanged, cursorReset, analysisReset, readReset, aiDisabled, readUnavailable
    case storage, locked, staleAction, expired, staleCode, notificationDenied, cannotSchedule
    case pendingRevocation, cannotAuthenticate, privatePushUnavailable

    var errorDescription: String? { coreText(rawValue) }

    static func response(status: Int, code: String, login: Bool = false) -> HubError {
        switch status {
        case 300..<400: return .redirect
        case 401: return login ? .invalidPassword : .unauthorized
        case 403: return ["origin_required", "origin_denied"].contains(code) ? .wrongOrigin : .forbidden
        case 429: return .rateLimited
        case 500...599: return .unavailable
        default: break
        }
        switch code {
        case "invalid_device" where login: return .unsupportedViewer
        case "invalid_name": return .invalidName
        case "epoch_changed": return .epochChanged
        case "cursor_reset", "invalid_cursor": return .cursorReset
        case "read_state_changed": return .readReset
        case "analysis_cursor_changed": return .analysisReset
        case "ai_disabled": return .aiDisabled
        case "invalid_message_id", "invalid_sender": return .staleAction
        default: return .invalidResponse
        }
    }

    static func transport(_ error: Error) -> HubError {
        if let error = error as? HubError { return error }
        guard let error = error as? URLError else { return .invalidResponse }
        switch error.code {
        case .serverCertificateUntrusted, .serverCertificateNotYetValid, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .secureConnectionFailed, .clientCertificateRejected,
             .clientCertificateRequired, .appTransportSecurityRequiresSecureConnection:
            return .trust
        default: return .offline
        }
    }

    var retryable: Bool {
        switch self {
        case .offline, .unavailable, .rateLimited, .readReset: return true
        default: return false
        }
    }
}
