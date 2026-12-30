import Darwin
import Foundation
import SwiptermKit

nonisolated protocol OperationFailure: LocalizedError, Sendable {
    var errorCode: String { get }
    var exitStatus: Int32 { get }
    var underlyingError: (any Error)? { get }
}

nonisolated extension OperationFailure {
    var exitStatus: Int32 { 1 }
    var underlyingError: (any Error)? { nil }
}

nonisolated struct OperationError: OperationFailure {
    enum Code: String, Codable, Sendable {
        case invalidArgument = "invalid_argument"
        case missingPrecondition = "missing_precondition"
        case invalidState = "invalid_state"
        case notFound = "not_found"
        case alreadyExists = "already_exists"
        case ambiguous
        case busy
        case activeContainer = "container_active"
        case notRunning = "container_not_running"
        case readOnly = "read_only"
        case notMounted = "not_mounted"
        case unsupportedPlatform = "unsupported_platform"
        case permissionDenied = "permission_denied"
        case promptRequired = "prompt_required"
        case canceled
        case ioError = "io_error"
        case networkError = "network_error"
        case executionFailed = "execution_failed"
        case internalError = "internal_error"

        var defaultExitStatus: Int32 {
            switch self {
            case .invalidArgument: 2
            case .canceled: 130
            default: 1
            }
        }
    }

    let errorCode: String
    let message: String
    let exitStatus: Int32
    let underlyingError: (any Error)?

    init(_ code: Code, _ message: String, status: Int32? = nil, underlying: (any Error)? = nil) {
        errorCode = code.rawValue
        self.message = message
        exitStatus = status ?? code.defaultExitStatus
        underlyingError = underlying
    }

    init(code: String, _ message: String, status: Int32 = 1, underlying: (any Error)? = nil) {
        errorCode = code
        self.message = message
        exitStatus = status
        underlyingError = underlying
    }

    var errorDescription: String? {
        message
    }

    static func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError {
            return true
        }
        if (error as? CocoaError)?.code == .userCancelled {
            return true
        }
        if (error as? URLError)?.code == .cancelled {
            return true
        }
        if let operationError = error as? OperationError, operationError.errorCode == Code.canceled.rawValue {
            return true
        }
        return false
    }

    static func classify(_ error: any Error) -> OperationError {
        if let existing = error as? OperationError {
            return existing
        }
        if let failure = error as? any OperationFailure {
            return OperationError(
                code: failure.errorCode,
                failure.errorDescription ?? error.diagnosticMessage,
                status: failure.exitStatus,
                underlying: failure.underlyingError ?? error
            )
        }
        if isCancellation(error) {
            return OperationError(.canceled, "canceled", status: 1, underlying: error)
        }
        if let posix = error as? POSIXError {
            let code: Code = switch posix.code.rawValue {
            case Darwin.ENOENT, Darwin.ESRCH: .notFound
            case Darwin.EEXIST: .alreadyExists
            case Darwin.EBUSY: .busy
            case Darwin.EROFS: .readOnly
            case Darwin.EACCES, Darwin.EPERM: .permissionDenied
            case Darwin.ENOTSUP, Darwin.EOPNOTSUPP: .unsupportedPlatform
            case Darwin.EINVAL: .invalidArgument
            case Darwin.ENOTTY: .promptRequired
            default: .ioError
            }
            return OperationError(code, error.diagnosticMessage, status: 1, underlying: error)
        }
        if let linux = error as? LinuxError {
            let code: Code = switch linux.rawValue {
            case 2, 3, 19: .notFound
            case 17: .alreadyExists
            case 16: .busy
            case 30: .readOnly
            case 1, 13: .permissionDenied
            case 22: .invalidArgument
            default: .ioError
            }
            return OperationError(code, error.diagnosticMessage, status: 1, underlying: error)
        }
        if let cocoa = error as? CocoaError {
            let code: Code = switch cocoa.code {
            case .fileNoSuchFile, .fileReadNoSuchFile: .notFound
            case .fileWriteFileExists: .alreadyExists
            case .fileReadNoPermission, .fileWriteNoPermission, .fileWriteVolumeReadOnly: .permissionDenied
            default: .ioError
            }
            return OperationError(code, error.diagnosticMessage, status: 1, underlying: error)
        }
        if error is URLError || error is HTTPStatusError {
            return OperationError(.networkError, error.diagnosticMessage, status: 1, underlying: error)
        }
        return OperationError(.executionFailed, error.diagnosticMessage, status: 1, underlying: error)
    }
}

nonisolated struct OperationErrorEnvelope: Encodable, Sendable {
    struct Detail: Encodable, Sendable {
        let code: String
        let message: String
    }

    let error: Detail

    init(_ failure: OperationError) {
        error = Detail(code: failure.errorCode, message: failure.message)
    }

    func encodedLine() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(self)
        data.append(0x0A)
        return data
    }
}

nonisolated extension ContainerError: OperationFailure {
    var errorCode: String {
        switch self {
        case .busy: OperationError.Code.busy.rawValue
        case .active: OperationError.Code.activeContainer.rawValue
        case .readOnly: OperationError.Code.readOnly.rawValue
        case .notMounted: OperationError.Code.notMounted.rawValue
        case .noMachine: OperationError.Code.notRunning.rawValue
        case .halted: "container_halted"
        }
    }
}
