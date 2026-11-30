// MIT License
//
// Copyright (c) 2016-present, Approov Ltd.
//
// Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files
// (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge,
// publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so,
// subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
// MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR
// ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH
// THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

import Approov
import Foundation
import NIOHPACK

/**
 * ApproovRequest stores information about a gRPC request being processed for Approov.
 *
 * gRPC requests carry no URL, query string or body at the interceptor layer. Only the target
 * hostname and port, the RPC path, the metadata `HPACKHeaders` and whether the channel uses TLS
 * are available.
 */
public struct ApproovRequest {
    public var hostname: String
    public var headers: HPACKHeaders
    public var path: String?
    /// The port of the channel, or nil for the default port of the scheme.
    public var port: Int?
    /// True only if the channel of the request uses TLS.
    public var usesTLS: Bool

    public init(hostname: String, headers: HPACKHeaders, path: String? = nil, port: Int? = nil, usesTLS: Bool) {
        self.hostname = hostname
        self.headers = headers
        self.path = path
        self.port = port
        self.usesTLS = usesTLS
    }

    /// The URL that the package gives the SDK: "https://<authority>" if the channel uses TLS, otherwise
    /// "http://<authority>".
    var url: String {
        return (usesTLS ? "https://" : "http://") + authority
    }

    /// The host, and the port when it is not the default port of the scheme (443 with TLS, 80 without). A scheme
    /// or path in the hostname is not used. The port parameter replaces a port in the hostname. A hostname with
    /// more than one ":" and no brackets is an IPv6 address: it gets brackets and has no port.
    var authority: String {
        let (host, hostPort) = hostAndPort
        guard let port = port ?? hostPort, port != (usesTLS ? 443 : 80) else {
            return host
        }
        return "\(host):\(port)"
    }

    /// The host without any port. grpc-swift sends the host without a port in ":authority", so this is the
    /// authority that message signing covers.
    var host: String {
        return hostAndPort.host
    }

    /// The host of the hostname and any port written in it. A scheme or path in the hostname is not used. A
    /// hostname with more than one ":" and no brackets is an IPv6 address: it gets brackets and has no port.
    private var hostAndPort: (host: String, port: Int?) {
        var host = Substring(hostname)
        if let range = host.range(of: "://") {
            host = host[range.upperBound...]
        }
        if let slash = host.firstIndex(of: "/") {
            host = host[..<slash]
        }
        if !host.hasPrefix("["), host.filter({ $0 == ":" }).count > 1 {
            host = Substring("[\(host)]")
        }
        var hostPort: Int?
        let hostEnd = host.hasPrefix("[") ? host.firstIndex(of: "]").map { host.index(after: $0) } : host.startIndex
        if let hostEnd, let colon = host[hostEnd...].lastIndex(of: ":") {
            hostPort = Int(host[host.index(after: colon)...])
            host = host[..<colon]
        }
        return (String(host), hostPort)
    }
}

/**
 * ApproovFetchDecision defines the possible results from an Approov request update.
 */
public enum ApproovFetchDecision {
    case ShouldProceed      // Proceed with request
    case ShouldRetry        // User can retry request
    case ShouldFail         // Request should not be made
    case ShouldIgnore       // Do not process request
}

/**
 * ApproovUpdateResponse contains the result of adding Approov protection to a request.
 */
public struct ApproovUpdateResponse {
    public internal(set) var request: ApproovRequest
    public internal(set) var decision: ApproovFetchDecision
    public internal(set) var sdkMessage: String
    public internal(set) var error: Error?
}

/**
 * ApproovRequestMutations stores information about changes made to a gRPC request
 * during Approov processing, such as token headers and substituted headers.
 *
 * gRPC has no query parameter substitution, so only header-based mutations are tracked.
 */
public class ApproovRequestMutations {
    private var tokenHeaderKey: String?
    private var traceIDHeaderKey: String?
    private var substitutionHeaderKeys: [String] = []

    public init() {}

    public func getTokenHeaderKey() -> String? {
        return tokenHeaderKey
    }

    public func setTokenHeaderKey(_ tokenHeaderKey: String) {
        self.tokenHeaderKey = tokenHeaderKey
    }

    public func getTraceIDHeaderKey() -> String? {
        return traceIDHeaderKey
    }

    public func setTraceIDHeaderKey(_ traceIDHeaderKey: String?) {
        self.traceIDHeaderKey = traceIDHeaderKey
    }

    public func getSubstitutionHeaderKeys() -> [String] {
        return substitutionHeaderKeys
    }

    public func setSubstitutionHeaderKeys(_ substitutionHeaderKeys: [String]) {
        self.substitutionHeaderKeys = substitutionHeaderKeys
    }
}

/**
 * ApproovServiceMutator provides an interface for modifying the behavior of
 * the ApproovService class by overriding the default implementations of the
 * defined callbacks. Opportunities to modify behavior are offered at key
 * points in the service and attestation flows.
 *
 * This is the gRPC form of the mutator: it omits query-parameter substitution
 * (which gRPC does not support) and operates on `HPACKHeaders` rather than URLs.
 */
public protocol ApproovServiceMutator {
    /**
     * Decides how to handle the token fetch result from an
     * ApproovService.precheck() operation.
     */
    func handlePrecheckResult(_ approovResults: ApproovTokenFetchResult) throws

    /**
     * Decides how to handle the token fetch result from an
     * ApproovService.fetchToken() operation.
     */
    func handleFetchTokenResult(_ approovResults: ApproovTokenFetchResult) throws

    /**
     * Decides how to handle the token fetch result from an
     * ApproovService.fetchSecureString() operation.
     */
    func handleFetchSecureStringResult(_ approovResults: ApproovTokenFetchResult,
                                       operation: String,
                                       key: String) throws

    /**
     * Decides how to handle the token fetch result from an
     * ApproovService.fetchCustomJWT() operation.
     */
    func handleFetchCustomJWTResult(_ approovResults: ApproovTokenFetchResult) throws

    /**
     * Decides whether a request should be processed in the interceptor or not.
     * Called at the start of the ApproovService interceptor processing.
     */
    func handleInterceptorShouldProcessRequest(_ request: ApproovRequest) throws -> Bool

    /**
     * Decides how to handle the token fetch result from a call to
     * Approov.fetchTokenAndWait() from within the interceptor.
     */
    func handleInterceptorFetchTokenResult(_ approovResults: ApproovTokenFetchResult,
                                           url: String) throws -> Bool

    /**
     * Decides how to handle the token fetch result while substituting headers
     * from within the interceptor.
     */
    func handleInterceptorHeaderSubstitutionResult(_ approovResults: ApproovTokenFetchResult,
                                                   header: String) throws -> Bool

    /**
     * Called after Approov has processed a network request, allowing further
     * modifications.
     */
    func handleInterceptorProcessedRequest(_ request: ApproovRequest,
                                           changes: ApproovRequestMutations) throws -> ApproovRequest

    /**
     * Decides whether certificate pinning should be applied to a hostname or not.
     */
    func handlePinningShouldProcessRequest(hostname: String) -> Bool
}

public extension ApproovServiceMutator {
    func handlePrecheckResult(_ approovResults: ApproovTokenFetchResult) throws {
        let status = approovResults.status
        switch status {
        case .rejected:
            throw ApproovError.rejectionError(message: "precheck: REJECTED",
                                              ARC: approovResults.arc,
                                              rejectionReasons: approovResults.rejectionReasons)
        case .noNetwork,
             .poorNetwork,
             .mitmDetected:
            throw ApproovError.networkingError(message: "precheck network error: " + ApproovService.statusName(status))
        case .success,
             .unknownKey:
            return
        default:
            throw ApproovError.permanentError(message: "precheck: " + ApproovService.statusName(status))
        }
    }

    func handleFetchTokenResult(_ approovResults: ApproovTokenFetchResult) throws {
        let status = approovResults.status
        switch status {
        case .success:
            return
        case .noNetwork,
             .poorNetwork,
             .mitmDetected:
            throw ApproovError.networkingError(message: "fetchToken network error: " + ApproovService.statusName(status))
        default:
            throw ApproovError.permanentError(message: "fetchToken: " + ApproovService.statusName(status))
        }
    }

    func handleFetchSecureStringResult(_ approovResults: ApproovTokenFetchResult,
                                       operation: String,
                                       key: String) throws {
        let status = approovResults.status
        switch status {
        case .rejected:
            throw ApproovError.rejectionError(message: "fetchSecureString \(operation) for \(key): REJECTED",
                                              ARC: approovResults.arc,
                                              rejectionReasons: approovResults.rejectionReasons)
        case .noNetwork,
             .poorNetwork,
             .mitmDetected:
            throw ApproovError.networkingError(message: "fetchSecureString \(operation) for \(key): " +
                                               ApproovService.statusName(status))
        case .success,
             .unknownKey:
            return
        default:
            throw ApproovError.permanentError(message: "fetchSecureString \(operation) for \(key): " +
                                              ApproovService.statusName(status))
        }
    }

    func handleFetchCustomJWTResult(_ approovResults: ApproovTokenFetchResult) throws {
        let status = approovResults.status
        switch status {
        case .rejected:
            throw ApproovError.rejectionError(message: "fetchCustomJWT: REJECTED",
                                              ARC: approovResults.arc,
                                              rejectionReasons: approovResults.rejectionReasons)
        case .noNetwork,
             .poorNetwork,
             .mitmDetected:
            throw ApproovError.networkingError(message: "fetchCustomJWT network error: " + ApproovService.statusName(status))
        case .success:
            return
        default:
            throw ApproovError.permanentError(message: "fetchCustomJWT: " + ApproovService.statusName(status))
        }
    }

    func handleInterceptorShouldProcessRequest(_ request: ApproovRequest) throws -> Bool {
        // gRPC has no natural request URL at the interceptor layer, so exclusion regexes are
        // matched against the URL that the package gives the SDK, followed by the path if present.
        let urlString = request.url + (request.path ?? "")
        let urlStringRange = NSRange(urlString.startIndex..<urlString.endIndex, in: urlString)
        for (_, regex) in ApproovService.getExclusionURLRegexs() {
            if regex.firstMatch(in: urlString, options: [], range: urlStringRange) != nil {
                return false
            }
        }
        return true
    }

    func handleInterceptorFetchTokenResult(_ approovResults: ApproovTokenFetchResult,
                                           url: String) throws -> Bool {
        let status = approovResults.status
        switch status {
        case .success,
             .noApproovService:
            return true
        case .unknownURL,
             .unprotectedURL:
            return false
        case .noNetwork,
             .poorNetwork,
             .mitmDetected:
            // With the status in the token header, network failures proceed.
            if ApproovService.getUseApproovStatusIfNoToken() {
                return true
            }
            throw ApproovStandardDecisions.made(.networkingError(message: "Approov token fetch for \(url): " +
                                                                 ApproovService.statusName(status)))
        default:
            throw ApproovStandardDecisions.made(.permanentError(message: "Approov token fetch for \(url): " +
                                                                ApproovService.statusName(status)))
        }
    }

    func handleInterceptorHeaderSubstitutionResult(_ approovResults: ApproovTokenFetchResult,
                                                   header: String) throws -> Bool {
        // A standard mutator never aborts a request because of a secure string: SUCCESS substitutes,
        // and the layer writes any other status into the placeholder.
        return approovResults.status == .success
    }

    func handleInterceptorProcessedRequest(_ request: ApproovRequest,
                                           changes: ApproovRequestMutations) throws -> ApproovRequest {
        return request
    }

    func handlePinningShouldProcessRequest(hostname: String) -> Bool {
        return true
    }
}

/// The default token decisions. The default mutator.
public final class ApproovCloseFailureMutator: ApproovServiceMutator, CustomStringConvertible {
    static let instance = ApproovCloseFailureMutator()
    private init() {}
    public var description: String { "ApproovServiceMutator.CLOSE_FAILURE" }
}

/// Never aborts a request: every failure status proceeds. Install it with setServiceMutator(.ALWAYS_PROCEED).
public final class ApproovAlwaysProceedMutator: ApproovServiceMutator, CustomStringConvertible {
    static let instance = ApproovAlwaysProceedMutator()
    private init() {}
    public var description: String { "ApproovServiceMutator.ALWAYS_PROCEED" }

    public func handleInterceptorFetchTokenResult(_ approovResults: ApproovTokenFetchResult,
                                                  url: String) throws -> Bool {
        switch approovResults.status {
        case .unknownURL, .unprotectedURL:
            return false
        default:
            return true
        }
    }
}

public extension ApproovServiceMutator where Self == ApproovCloseFailureMutator {
    static var CLOSE_FAILURE: ApproovCloseFailureMutator { ApproovCloseFailureMutator.instance }
    /// The out-of-the-box mutator: CLOSE_FAILURE.
    static var DEFAULT: ApproovServiceMutator { ApproovCloseFailureMutator.instance }
}

public extension ApproovServiceMutator where Self == ApproovAlwaysProceedMutator {
    static var ALWAYS_PROCEED: ApproovAlwaysProceedMutator { ApproovAlwaysProceedMutator.instance }
}

@available(*, deprecated, message: "Use .DEFAULT or .CLOSE_FAILURE, for example ApproovService.setServiceMutator(.CLOSE_FAILURE).")
public struct ApproovServiceMutatorDefault: ApproovServiceMutator, CustomStringConvertible {
    public static let shared = ApproovServiceMutatorDefault()
    public var description: String { "ApproovServiceMutator.DEFAULT" }
    private init() {}
}

// ApproovStandardDecisions records the errors that the standard decisions throw during one hook call, so that
// they are told apart from an error the app's own code threw, also when a custom mutator inherits or calls
// them. Hooks run synchronously inside updateRequestWithApproov, so the record is kept per thread.
final class ApproovStandardDecisions {
    private static let key = "io.approov.service.grpc.ApproovStandardDecisions"
    private let lock = NSLock()
    private var made: [String] = []

    /// Runs a hook call with this record as the current one on this thread.
    static func withCurrent<T>(_ decisions: ApproovStandardDecisions, _ call: () throws -> T) rethrows -> T {
        let dictionary = Thread.current.threadDictionary
        let previous = dictionary[key]
        dictionary[key] = decisions
        defer { dictionary[key] = previous }
        return try call()
    }

    /// Records an error as a standard decision of the current hook call, and returns it to be thrown.
    static func made(_ error: ApproovError) -> ApproovError {
        (Thread.current.threadDictionary[key] as? ApproovStandardDecisions)?.record(error)
        return error
    }

    private func record(_ error: ApproovError) {
        lock.lock()
        defer { lock.unlock() }
        made.append(String(reflecting: error))
    }

    /// True if the error is one of the standard decisions of this call, with the same case and values.
    func contains(_ error: ApproovError) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return made.contains(String(reflecting: error))
    }
}
