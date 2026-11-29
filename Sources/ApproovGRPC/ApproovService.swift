// ApproovService for integrating Approov into apps using GRPC.
//
// MIT License
//
// Copyright (c) 2016-present, Critical Blue Ltd.
//
// Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated
// documentation files (the "Software"), to deal in the Software without restriction, including without limitation the
// rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to
// permit persons to whom the Software is furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all copies or substantial portions of the
// Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE
// WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
// COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
// OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

import Approov
import Foundation
import NIO
import NIOConcurrencyHelpers
import NIOHPACK
import os.log


/**
 * Approov error conditions
 */
public enum ApproovError: Error, LocalizedError {
    case initializationFailure(message: String)
    case configurationError(message: String)
    case pinningError(message: String)
    case networkingError(message: String)
    case permanentError(message: String)
    case rejectionError(message: String, ARC: String, rejectionReasons: String)
    case runtimeError(message: String)
    public var localizedDescription: String {
        get {
            switch self {
            case let .initializationFailure(message),
                let .configurationError(message),
                let .pinningError(message),
                let .networkingError(message),
                let .permanentError(message),
                let .runtimeError(message):
                return message
            case let .rejectionError(message, ARC, rejectionReasons):
                var info: String = ""
                if !ARC.isEmpty {
                    info += ", ARC: " + ARC
                }
                if !rejectionReasons.isEmpty {
                    info += ", reasons: " + rejectionReasons
                }
                return message + info
            }
        }
    }
    public var errorDescription: String? {
        return localizedDescription
    }
}

/**
 * Log level for controlling the verbosity of os_log output from the ApproovService
 */
public enum ApproovLogLevel: Int, Comparable {
    case off = 0
    case error = 1
    case warning = 2
    case info = 3
    case debug = 4
    public static func < (lhs: ApproovLogLevel, rhs: ApproovLogLevel) -> Bool {
        return lhs.rawValue < rhs.rawValue
    }
}

/** ApproovService provides a mediation layer to the Approov SDK itself */
public class ApproovService {

    /** Private initializer to disallow instantiation as this is a static only class */
    fileprivate init(){}

    /** Lock to manage intialization */
    private static let initLock = NIOLock()

    /** Status of Approov SDK initialisation */
    private static var approovSDKInitialised = false

    /** Lock for the logging level and the test log sink */
    private static let logLock = NIOLock()

    /** Current logging level; initialize never resets it */
    private static var _logLevel: ApproovLogLevel = .info

    /** Receives every line that the layer writes, with its level. For tests only. */
    private static var _logSink: ((ApproovLogLevel, String) -> Void)? = nil

    static var logLevel: ApproovLogLevel {
        get { logLock.withLock { _logLevel } }
        set { logLock.withLock { _logLevel = newValue } }
    }

    static var logSink: ((ApproovLogLevel, String) -> Void)? {
        get { logLock.withLock { _logSink } }
        set { logLock.withLock { _logSink = newValue } }
    }

    @available(*, deprecated, renamed: "setLoggingLevel(_:)")
    public static var loggingLevel: ApproovLogLevel {
        get { logLevel }
        set { logLevel = newValue }
    }

    /**
     * Sets the logging level of the layer. Each level writes its own severity and the more severe
     * ones. OFF silences the layer. It can be called at any time, and initialize does not change it.
     */
    public static func setLoggingLevel(_ level: ApproovLogLevel) {
        logLevel = level
    }

    /**
     * Writes one log line if the logging level allows its level. Every line of the layer goes through here,
     * so OFF silences the layer. The message is built only if the line is written.
     */
    static func log(_ level: ApproovLogLevel, _ message: @autoclosure () -> String) {
        guard level != .off, logLevel >= level else {
            return
        }
        let line = message()
        logSink?(level, line)
        let type: OSLogType
        switch level {
        case .error: type = .error
        case .info: type = .info
        case .debug: type = .debug
        default: type = .default
        }
        os_log("%{public}@", type: type, line)
    }

    /**
     * Initializes the ApproovService with an account configuration.
     *
     * The service layer never short-circuits an initialization call
     * carrying a non-empty config based on its own internal state: every non-empty config (including
     * the same config with a different comment, or a different config) is forwarded directly to the
     * native Approov SDK. If the SDK rejects the call the failure is surfaced and the service-layer
     * state is left completely unchanged. If the SDK confirms success (or we are in empty-config
     * bypass mode), the service-layer state is reset and re-applied, including resetting the custom
     * service mutator to the default. An empty config after a valid config is the only case that is
     * ignored without being forwarded.
     *
     * @param config the configuration string, or empty for no SDK initialization. The configuration string is obtained
     *               using `approov sdk -getConfigString` or through an Approov onboarding email.
     * @param comment is an optional comment to be passed to the SDK.
     */
    public static func initialize(config: String, comment: String? = nil) throws {
        try initLock.withLock {
            let isEnabled = !config.isEmpty

            // Empty Configuration after Valid Configuration: once initialized with a valid
            // non-empty config, a later empty-config init is ignored and NOT forwarded to the SDK.
            if approovSDKInitialised && config.isEmpty && !((approovConfigString ?? "").isEmpty) {
                log(.info, "ApproovService already initialized with a valid config; ignoring empty configuration")
                return
            }

            // Configuration Options and Forwarding Requirement: forward all non-empty configs to
            // the native SDK without any internal short-circuit. State is only modified after the SDK
            // confirms success, preserving the current operating mode (protected or bypass) on failure.
            if isEnabled {
                do {
                    try Approov.initialize(config, updateConfig: "auto", comment: comment)
                    log(.info, "ApproovService: Approov SDK initialized")
                } catch {
                    let nsError = error as NSError
                    if nsError.code == 0, nsError.domain == "Foundation._GenericObjCError" {
                        // Same Config Re-initialization: the native SDK returned false (already
                        // initialized with the same config). Swift bridges this BOOL=NO into a thrown
                        // Foundation._GenericObjCError(code: 0); treat it as success.
                        log(.info, "ApproovService: Approov SDK already initialized")
                    } else {
                        // Different Non-empty Config Re-initialization / General Initialization
                        // Failure: surface the failure and leave the service-layer state unchanged.
                        let errorMessage = "Error initializing Approov SDK: \(nsError.localizedDescription)"
                        log(.error, "ApproovService: \(errorMessage)")
                        throw ApproovError.initializationFailure(message: errorMessage)
                    }
                }
            }

            // Service-Layer State Only Updated On Success: now that the platform SDK has
            // confirmed success (or we are in empty-config bypass mode), reset and re-apply the
            // service-layer state. This includes the "Service Mutator Reset" requirement:
            // the custom service mutator is reset to the default on every successful initialization.
            approovSDKInitialised = false
            approovConfigString = config

            stateLock.withLock {
                _bindHeader = ""
                _approovTokenHeader = "Approov-Token"
                _approovTokenPrefix = ""
                _approovTraceIDHeader = "Approov-TraceID"
                _serviceMutator = ApproovCloseFailureMutator.instance
                _useApproovStatusIfNoToken = false
                _lastARC = ""
                substitutionHeaders = [:]
                exclusionURLRegexs = [:]
            }

            approovSDKInitialised = true
            if isEnabled {
                Approov.setUserProperty("approov-service-grpc/dev")
            }
        }
    }

    /**
     * Resets the ApproovService state for testing.
     * This is a testing requirement and has no production use case.
     */
    static func resetForTesting() {
        initLock.withLock {
            approovSDKInitialised = false
            stateLock.withLock {
                _approovConfigString = nil
                _bindHeader = ""
                _approovTokenHeader = "Approov-Token"
                _approovTokenPrefix = ""
                _approovTraceIDHeader = "Approov-TraceID"
                _serviceMutator = ApproovCloseFailureMutator.instance
                _useApproovStatusIfNoToken = false
                _lastARC = ""
                deviceClockWarned = false
                substitutionHeaders = [:]
                exclusionURLRegexs = [:]
            }
            ApproovDefaultMessageSigning.resetMissingSignatureLogsForTesting()
        }
    }

    /** Lock to manage variable access */
    private static let stateLock = NIOLock()

    /** Serializes setting the binding value and fetching the token, as the SDK holds one binding value */
    static let bindingLock = NSLock()

    /** ARC of the most recent fetch the layer made */
    private static var _lastARC = ""

    /** True once the device clock has been used for want of the Approov servers' time */
    private static var deviceClockWarned = false

    /** Map of names for headers that should have their values substituted for secure strings, mapped to their
     * required prefixes */
    private static var substitutionHeaders: Dictionary<String, String> = [:]

    /** Set of URL regexs that should be excluded from any Approov protection, mapped to the compiled pattern */
    private static var exclusionURLRegexs: Dictionary<String, NSRegularExpression> = [:]

    /** Approov TraceID optional header */
    private static var _approovTraceIDHeader: String? = "Approov-TraceID"

    /** Use Approov fetch status if token is empty */
    private static var _useApproovStatusIfNoToken = false

    /** The mutator instance used to control ApproovService behavior at key points in the flow. */
    private static var _serviceMutator: ApproovServiceMutator = ApproovCloseFailureMutator.instance

    /** Bind Header string */
    private static var _bindHeader = ""

    /**
     * Sets a binding header that must be present on all requests using the Approov service. A
     * header should be chosen whose value is unchanging for most requests (such as an
     * Authorization header). A hash of the header value is included in the issued Approov tokens
     * to bind them to the value. This may then be verified by the backend API integration. This
     * method should typically only be called once.
     */
    public static var bindHeader: String {
        get {
            var bindHeader = ""
            stateLock.withLock {
                bindHeader = _bindHeader
            }
            return bindHeader
        }
        set {
            stateLock.withLock {
                _bindHeader = newValue
            }
        }
    }

    /** Approov token default header */
    private static var _approovTokenHeader = "Approov-Token"

    /** Approov token custom prefix: any prefix to be added such as "Bearer " */
    private static var _approovTokenPrefix = ""

    /**
     * Sets the header that carries the Approov token, and an optional prefix such as "Bearer ".
     * By default the token is on "Approov-Token" with no prefix.
     */
    public static func setTokenHeader(header: String, prefix: String?) {
        stateLock.withLock {
            _approovTokenHeader = header
            _approovTokenPrefix = prefix ?? ""
        }
        log(.debug, "ApproovService: setTokenHeader: \(header) \(prefix ?? "")")
    }

    public static func getTokenHeader() -> String {
        stateLock.withLock { _approovTokenHeader }
    }

    public static func getTokenPrefix() -> String {
        stateLock.withLock { _approovTokenPrefix }
    }

    @available(*, deprecated, message: "Use setTokenHeader(header:prefix:), getTokenHeader() and getTokenPrefix().")
    public static var approovTokenHeaderAndPrefix: (approovTokenHeader: String, approovTokenPrefix: String) {
        get { (getTokenHeader(), getTokenPrefix()) }
        set { setTokenHeader(header: newValue.approovTokenHeader, prefix: newValue.approovTokenPrefix) }
    }

    /** Initialization configuration string used for the current initialization. This is committed
     * on every successful init (including a repeat of the same config and the upgrade from bypass to protected) so the
     * service-layer state reflects the most recently accepted configuration. */
    private static var _approovConfigString: String?

    // Public setter/getter for configuration
    static var approovConfigString: String? {
        set (newValue) {
            stateLock.withLock {
                _approovConfigString = newValue
            }
        }
        get {
            stateLock.withLock {
                return _approovConfigString
            }
        }
    }

    /**
     * Returns true if Approov is initialized and enabled (i.e. has a valid configuration).
     */
    public static func isApproovEnabled() -> Bool {
        // Read under initLock: initialize() clears this flag, resets state, then sets it again, so an
        // unsynchronised read can observe the window in between and report "not enabled" while the
        // process is protected - which silently drops the token from a request and Approov pinning
        // from a handshake. It is also a data race: this is read from NIO event loops, the pinning
        // callback queue and application threads while initialize() writes it.
        guard initLock.withLock({ approovSDKInitialised }) else { return false }
        let config = approovConfigString ?? ""
        return !config.isEmpty
    }

    /**
     * Indicates whether the service layer has been initialized. Returns true once initialized,
     * including empty-config bypass mode (i.e. reflects approovSDKInitialised).
     */
    public static func isInitialized() -> Bool {
        initLock.withLock {
            approovSDKInitialised
        }
    }

    /** True once any initialize has succeeded, bypass mode included: the layer processes requests */
    public static func isApproovServiceEnabled() -> Bool {
        isInitialized()
    }

    /** True once the Approov SDK is initialized and Approov protection is active */
    public static func isApproovProtectionEnabled() -> Bool {
        isApproovEnabled()
    }

    /**
     * Sets the header that carries the Approov trace ID. Nil disables it. By default the trace ID
     * is on "Approov-TraceID".
     */
    public static func setTraceIDHeader(header: String?) {
        stateLock.withLock { _approovTraceIDHeader = header }
        log(.debug, "ApproovService: setTraceIDHeader: \(header ?? "nil")")
    }

    public static func getTraceIDHeader() -> String? {
        stateLock.withLock { _approovTraceIDHeader }
    }

    @available(*, deprecated, renamed: "setTraceIDHeader(header:)")
    public static func setApproovTraceIDHeader(header: String?) {
        setTraceIDHeader(header: header)
    }

    @available(*, deprecated, renamed: "getTraceIDHeader()")
    public static func getApproovTraceIDHeader() -> String? {
        getTraceIDHeader()
    }

    /**
     * When enabled, if an Approov token cannot be fetched the token header holds the status name,
     * such as NO_NETWORK, and network failures proceed instead of failing the request.
     */
    public static func setUseApproovStatusIfNoToken(shouldUse: Bool) {
        stateLock.withLock {
            _useApproovStatusIfNoToken = shouldUse
        }
    }

    public static func getUseApproovStatusIfNoToken() -> Bool {
        stateLock.withLock { _useApproovStatusIfNoToken }
    }

    /**
     * Installs a service mutator, such as .ALWAYS_PROCEED or your own, that makes the decisions at
     * key points in the service and attestation flows. Pass nil to restore the default, .CLOSE_FAILURE.
     */
    public static func setServiceMutator(_ mutator: ApproovServiceMutator?) {
        stateLock.withLock {
            _serviceMutator = mutator ?? ApproovCloseFailureMutator.instance
        }
    }

    public static func getServiceMutator() -> ApproovServiceMutator {
        stateLock.withLock { _serviceMutator }
    }

    /**
     * Logs that an Approov-dependent method was invoked while the platform SDK is not active,
     * distinguishing "initialized in bypass mode (empty config)" from "service layer not
     * initialized at all" so the two states can be told apart in the logs.
     */
    private static func logApproovUnavailable(_ method: String) {
        guard logLevel >= .error else {
            return
        }
        let initialized = isInitialized()
        let enabled = isApproovEnabled()
        if initialized && !enabled {
            log(.error, "ApproovService: \(method): Approov is disabled (initialized in bypass mode); ignoring call")
        } else {
            log(.error, "ApproovService: \(method): service layer not initialized")
        }
    }

    /**
     * Runs a throwing operation (typically a service mutator callback) and guarantees that any
     * error escaping is an `ApproovError`. A custom mutator may throw an arbitrary `Error`; this
     * wraps such values as `ApproovError.permanentError` so the documented public throwing
     * contract holds.
     */
    private static func wrappingApproovError<T>(_ context: String, _ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as ApproovError {
            throw error
        } catch {
            throw ApproovError.permanentError(message: "\(context): \(error.localizedDescription)")
        }
    }

    /**
     * Sets a development key indicating that the app is a development version and it should
     * pass attestation even if the app is not registered or it is running on an emulator. The
     * development key value can be rotated at any point in the account if a version of the app
     * containing the development key is accidentally released. This is primarily
     * used for situations where the app package must be modified or resigned in
     * some way as part of the testing process.
     *
     * @param devKey is the development key to be used
     */
    public static func setDevKey(devKey: String) {
        if !isApproovEnabled() {
            logApproovUnavailable("setDevKey")
            return
        }
        Approov.setDevKey(devKey)
        log(.debug, "ApproovService: setDevKey")
    }

    /**
     * Adds an Approov token and substitutes header values as defined in substitutionHeaders in the headers if present.
     * If no token is added and no substitution is made then the original collection of headers are returned, otherwise
     * a new one is constructed with the updated headers values. If it is not currently possible to fetch a token or
     * secure strings due to networking issues then ApproovError.networkingError is thrown and a user initiated retry of
     * the operation should be allowed. ApproovError.rejectionError may be thrown if the attestation fails and secure
     * strings cannot be obtained. Other ApproovExecptions represent a more permanent error condition.
     *
     * Note this is a blocking function and must not be called from the UI thread!
     *
     * @param headers is the collection of headers to be updated
     * @param port is the port of the channel, or nil for the default port of the scheme
     * @param usesTLS is true only if the channel uses TLS. A channel without TLS gets no Approov change.
     * @return headers passed in, or modified by adding an Approov token header and new header values if required
     * @throws ApproovError if it is not possible to obtain secure strings for substitution
     */
    public static func updateRequestHeaders(headers: HPACKHeaders, hostname: String, path: String? = nil,
                                            port: Int? = nil, usesTLS: Bool = true) throws -> HPACKHeaders {
        let request = ApproovRequest(hostname: hostname, headers: headers, path: path, port: port, usesTLS: usesTLS)
        let response = updateRequestWithApproov(request: request)
        if let error = response.error {
            throw error
        }
        switch response.decision {
        case .ShouldProceed, .ShouldIgnore:
            return response.request.headers
        case .ShouldRetry:
            throw ApproovError.networkingError(message: "Token fetch for \(hostname): \(response.sdkMessage)")
        case .ShouldFail:
            throw ApproovError.permanentError(message: "Token fetch for \(hostname): \(response.sdkMessage)")
        }
    }

    /**
     * Maps an error thrown by a mutator callback (or internal processing) onto a decision and an
     * error on the response. Networking errors map to ShouldRetry; everything else to ShouldFail.
     */
    private static func applyMutatorError(_ error: Error,
                                          response: inout ApproovUpdateResponse,
                                          context: String) {
        if let approovError = error as? ApproovError {
            response.error = approovError
            switch approovError {
            case .networkingError:
                response.decision = .ShouldRetry
            default:
                response.decision = .ShouldFail
            }
        } else {
            response.error = ApproovError.permanentError(message: "\(context): \(error.localizedDescription)")
            response.decision = .ShouldFail
        }
    }

    /**
     * Mutator-integrated request processing. Builds an ApproovRequest, runs the configured
     * service mutator at each decision point (exclusion, token fetch, header substitution and
     * the final processed-request hook) and returns the resulting decision and mutated request.
     *
     * gRPC carries no URL/query/body at the interceptor layer, so only header-based mutation and
     * (hostname-based) exclusion matching are performed.
     */
    public static func updateRequestWithApproov(request: ApproovRequest) -> ApproovUpdateResponse {
        let hostname = request.hostname
        let changes = ApproovRequestMutations()

        if !isApproovEnabled() {
            log(.info, "ApproovService: Approov unavailable, forwarding: \(hostname)")
            return ApproovUpdateResponse(request: request, decision: .ShouldIgnore, sdkMessage: "", error: nil)
        }

        let mutator = getServiceMutator()

        // Exclusion check: an excluded request is forwarded without any mutation.
        do {
            if try !mutator.handleInterceptorShouldProcessRequest(request) {
                log(.info, "ApproovService: excluded, forwarding: \(hostname)")
                return ApproovUpdateResponse(request: request, decision: .ShouldIgnore, sdkMessage: "", error: nil)
            }
        } catch {
            var response = ApproovUpdateResponse(request: request, decision: .ShouldFail, sdkMessage: "", error: nil)
            applyMutatorError(error, response: &response, context: "Interceptor should process request")
            return response
        }

        var response = ApproovUpdateResponse(request: request, decision: .ShouldFail, sdkMessage: "", error: nil)

        // the value of the binding header, found without regard to case, if the request carries it
        let bindHeader = stateLock.withLock { _bindHeader }
        let bindingValue = bindHeader.isEmpty ? nil : request.headers.first(name: bindHeader)

        // fetch the Approov token, bound to the binding value if there is one
        let url = request.url
        let approovResult = fetchToken(for: url, bindingValue: bindingValue)
        recordLastARC(approovResult)
        log(.debug, "ApproovService: update headers \(hostname): \(approovResult.loggableToken())")
        if approovResult.isConfigChanged {
            Approov.fetchConfig()
            log(.info, "ApproovService: dynamic configuration update received")
        }
        response.sdkMessage = Approov.string(from: approovResult.status)

        // A protected channel, which can carry secrets, is a token-protected API (SUCCESS) or a secrets-only API
        // (UNPROTECTED_URL). Any other status but UNKNOWN_URL is a failure status, which says nothing about the
        // host, so there the pin set decides.
        let status = approovResult.status
        let isFailure = status != .success && status != .unprotectedURL && status != .unknownURL
        let isProtectedChannel = status == .success || status == .unprotectedURL

        // A failure for a host that is not listed goes out untouched. A standard decision is ignored, and only the
        // app's own throw aborts it.
        if isFailure && !isListedHost(hostname) {
            let decisions = ApproovStandardDecisions()
            do {
                _ = try ApproovStandardDecisions.withCurrent(decisions) {
                    try mutator.handleInterceptorFetchTokenResult(approovResult, url: url)
                }
            } catch let approovError as ApproovError where decisions.contains(approovError) {
                // a standard decision does not apply to a host that is not listed
            } catch {
                applyMutatorError(error, response: &response, context: "Approov token fetch")
                return response
            }
            log(.debug, "ApproovService: \(hostname) proceeds untouched after \(statusName(status)), host not listed")
            response.decision = .ShouldProceed
            return response
        }

        let shouldAddToken: Bool
        do {
            shouldAddToken = try mutator.handleInterceptorFetchTokenResult(approovResult, url: url)
        } catch {
            applyMutatorError(error, response: &response, context: "Approov token fetch")
            return response
        }
        response.decision = .ShouldProceed
        // A channel without TLS gets no change from Approov: no token or trace header, no secure strings and no
        // signatures. The mutator only decides if the call fails or goes out.
        if !request.usesTLS {
            log(.debug, "ApproovService: \(hostname) proceeds unchanged, the channel does not use TLS")
            return response
        }
        if isFailure {
            log(.debug, "ApproovService: \(hostname) proceeds after \(statusName(status)), ARC: \(approovResult.arc), reasons: \(approovResult.rejectionReasons)")
        }
        if !shouldAddToken && !isProtectedChannel {
            return response
        }

        // The token and trace headers. After a failure the token header holds an empty token, or the status name
        // with setUseApproovStatusIfNoToken.
        if shouldAddToken && status != .unknownURL && status != .unprotectedURL {
            let (tokenHeader, tokenPrefix, useStatus, traceHeader) = stateLock.withLock {
                (_approovTokenHeader, _approovTokenPrefix, _useApproovStatusIfNoToken, _approovTraceIDHeader)
            }
            let token = (approovResult.token.isEmpty && useStatus) ? statusName(status) : approovResult.token
            guard isHeaderCarriable(tokenPrefix) else {
                return failed(&response, "Approov header \(tokenHeader): invalid character in the token prefix")
            }
            guard isHeaderCarriable(token) else {
                return failed(&response, "Approov header \(tokenHeader): invalid character in SDK token")
            }
            response.request.headers.replaceOrAdd(name: tokenHeader, value: tokenPrefix + token)
            changes.setTokenHeaderKey(tokenHeader)
            let traceID = approovResult.traceID
            if let traceHeader, !traceHeader.isEmpty, !traceID.isEmpty {
                guard isHeaderCarriable(traceID) else {
                    return failed(&response, "Approov header \(traceHeader): invalid character in SDK trace ID")
                }
                response.request.headers.replaceOrAdd(name: traceHeader, value: traceID)
                changes.setTraceIDHeaderKey(traceHeader)
            }
        }

        // Secure strings only on a protected channel.
        if isProtectedChannel {
            do {
                try substituteHeaders(&response.request, mutator: mutator, changes: changes)
            } catch {
                applyMutatorError(error, response: &response, context: "Header substitution")
                return response
            }
        }

        // Call the processed request callback for any final modifications.
        do {
            response.request = try mutator.handleInterceptorProcessedRequest(response.request, changes: changes)
        } catch {
            applyMutatorError(error, response: &response, context: "Interceptor processed request")
            return response
        }
        return response
    }

    /** Fails the request with a configuration error, which is logged. The message never quotes a value. */
    private static func failed(_ response: inout ApproovUpdateResponse, _ message: String) -> ApproovUpdateResponse {
        log(.error, "ApproovService: " + message)
        response.decision = .ShouldFail
        response.error = ApproovError.configurationError(message: "ApproovService: " + message)
        return response
    }

    /** The rejection reasons for a log line, when the SDK gives them, otherwise nothing. */
    private static func reasonsField(_ result: ApproovTokenFetchResult) -> String {
        return result.rejectionReasons.isEmpty ? "" : ", reasons: \(result.rejectionReasons)"
    }

    /**
     * Substitutes the secure string headers of a request. SUCCESS puts the secure string in place of the key,
     * UNKNOWN_KEY leaves the value as the app wrote it, and any other status replaces the key with the status name.
     */
    private static func substituteHeaders(_ request: inout ApproovRequest, mutator: ApproovServiceMutator,
                                          changes: ApproovRequestMutations) throws {
        var substituted: [String] = []
        for (header, prefix) in getSubstitutionHeaders() {
            guard let value = request.headers.first(name: header), value.hasPrefix(prefix), value.count > prefix.count else {
                continue
            }
            let key = String(value.dropFirst(prefix.count))
            let result = Approov.fetchSecureStringAndWait(key, nil)
            recordLastARC(result)
            log(.debug, "ApproovService: header substitution: \(header), \(statusName(result.status)), ARC: \(result.arc)\(reasonsField(result))")
            let accepted = try mutator.handleInterceptorHeaderSubstitutionResult(result, header: header)
            if result.status == .success {
                guard accepted, let secret = result.secureString else {
                    continue
                }
                if isHeaderCarriable(secret) {
                    request.headers.replaceOrAdd(name: header, value: prefix + secret)
                    substituted.append(header)
                } else {
                    log(.warning, "ApproovService: secure string header \(header) not substituted: the value cannot be carried in a header")
                }
            } else if result.status == .unknownKey {
                // not a secure string key, so the value is the app's own and is left as it is
            } else {
                request.headers.replaceOrAdd(name: header, value: prefix + statusName(result.status))
            }
        }
        if !substituted.isEmpty {
            changes.setSubstitutionHeaderKeys(substituted)
        }
    }

    /// True if the host is a key of the pins map other than "*", compared as pins are looked up.
    static func isListedHost(_ hostname: String) -> Bool {
        guard let pins = Approov.getPins("public-key-sha256") else {
            return false
        }
        let wanted = normalisedHost(hostname)
        return pins.keys.contains { $0 != "*" && normalisedHost($0) == wanted }
    }

    /// A host as pins are looked up: no scheme, path or port, lowercase, with one trailing dot removed.
    static func normalisedHost(_ hostname: String) -> String {
        var host = Substring(hostname.lowercased())
        if let range = host.range(of: "://") {
            host = host[range.upperBound...]
        }
        if let slash = host.firstIndex(of: "/") {
            host = host[..<slash]
        }
        if !host.hasPrefix("["), let colon = host.lastIndex(of: ":") {
            host = host[..<colon]
        }
        if host.hasSuffix(".") {
            host = host.dropLast()
        }
        return String(host)
    }

    /// True if a header can carry the value unchanged: tab and printable ASCII only.
    static func isHeaderCarriable(_ value: String) -> Bool {
        return value.unicodeScalars.allSatisfy { $0 == "\t" || ($0.value >= 0x20 && $0.value <= 0x7E) }
    }

    /**
     * Adds the name of a header which should be subject to secure strings substitution. This
     * means that if the header is present then the value will be used as a key to look up a
     * secure string value which will be substituted into the header value instead. This allows
     * easy migration to the use of secure strings. A required prefix may be specified to deal
     * with cases such as the use of "Bearer " prefixed before values in an authorization header.
     *
     * @param header is the header to be marked for substitution
     * @param prefix is any required prefix to the value being substituted or nil if not required
     */
    public static func addSubstitutionHeader(header: String, prefix: String?) {
        if prefix == nil {
            stateLock.withLock {
                substitutionHeaders[header] = ""
            }
        } else {
            stateLock.withLock {
                substitutionHeaders[header] = prefix
            }
        }
    }

    /**
     * Removes the name of a header if it exists from the secure strings substitution dictionary.
     */
    public static func removeSubstitutionHeader(header: String) {
        stateLock.withLock {
            if substitutionHeaders[header] != nil {
                substitutionHeaders.removeValue(forKey: header)
            }
        }
    }

    public static func getSubstitutionHeaders() -> Dictionary<String, String> {
        stateLock.withLock { substitutionHeaders }
    }

    /**
     * Adds an exclusion URL regular expression. Requests whose URL matches any registered
     * exclusion regex are forwarded by the interceptor without Approov request mutation.
     *
     * gRPC has no natural request URL at the interceptor layer, so the regex is matched against
     * "https://<host>[:<port>]<path>", or "http://<host>[:<port>]<path>" for a channel without TLS. This is a
     * limitation of the gRPC adaptation compared to URL-based service layers.
     */
    public static func addExclusionURLRegex(urlRegex: String) {
        stateLock.withLock {
            do {
                let regex = try NSRegularExpression(pattern: urlRegex, options: [])
                exclusionURLRegexs[urlRegex] = regex
                log(.debug, "ApproovService: addExclusionURLRegex: \(urlRegex)")
            } catch {
                // The pattern was rejected and no exclusion was registered; surface this at error
                // level so callers are not left believing an invalid regex took effect.
                log(.error, "ApproovService: addExclusionURLRegex: \(urlRegex) rejected, exclusion NOT added: \(error.localizedDescription)")
            }
        }
    }

    /**
     * Removes an exclusion URL regular expression previously added using addExclusionURLRegex.
     */
    public static func removeExclusionURLRegex(urlRegex: String) {
        stateLock.withLock {
            if exclusionURLRegexs[urlRegex] != nil {
                exclusionURLRegexs.removeValue(forKey: urlRegex)
                log(.debug, "ApproovService: removeExclusionURLRegex: \(urlRegex)")
            }
        }
    }

    public static func getExclusionURLRegexs() -> Dictionary<String, NSRegularExpression> {
        stateLock.withLock { exclusionURLRegexs }
    }

    /**
     * Gets the device ID used by Approov to identify the particular device that the SDK is running on. Note
     * that different Approov apps on the same device will return a different ID. Moreover, the ID may be
     * changed by an uninstall and reinstall of the app.
     *
     * @return String of the device ID
     * @throws ApproovError if there was a problem
     */
    public static func getDeviceID() throws -> String {
        if !isApproovEnabled() {
            logApproovUnavailable("getDeviceID")
            throw ApproovError.permanentError(message: "getDeviceID: SDK not initialized")
        }
        if let deviceID: String = Approov.getDeviceID() {
            log(.debug, "ApproovService: getDeviceID: \(deviceID)")
            return deviceID
        }
        throw ApproovError.runtimeError(message: "getDeviceID: no device ID")
    }

    /**
     * Directly sets the data hash to be included in subsequently fetched Approov tokens. If the hash is
     * different from any previously set value then this will cause the next token fetch operation to
     * fetch a new token with the correct payload data hash. The hash appears in the
     * 'pay' claim of the Approov token as a base64 encoded string of the SHA256 hash of the
     * data. Note that the data is hashed locally and never sent to the Approov cloud service.
     *
     * @param data is the data to be hashed and set in the token
     */
    public static func setDataHashInToken(data: String) {
        if !isApproovEnabled() {
            logApproovUnavailable("setDataHashInToken")
            return
        }
        bindingLock.lock()
        Approov.setDataHashInToken(data)
        bindingLock.unlock()
        log(.debug, "ApproovService: setDataHashInToken")
    }

    /**
     * Performs an Approov token fetch for the given URL. This should be used in situations where it
     * is not possible to use the networking interception to add the token. This will
     * likely require network access so may take some time to complete. If the attestation fails
     * for any reason then an ApproovError is thrown. This will be ApproovNetworkException for
     * networking issues wher a user initiated retry of the operation should be allowed. Note that
     * the returned token should NEVER be cached by your app, you should call this function when
     * it is needed.
     *
     * @param url is the URL giving the domain for the token fetch
     * @return String of the fetched token
     * @throws ApproovError if there was a problem
     */
    public static func fetchToken(url: String) throws -> String {
        if !isApproovEnabled() {
            logApproovUnavailable("fetchToken")
            throw ApproovError.permanentError(message: "fetchToken: SDK not initialized")
        }
        let result: ApproovTokenFetchResult = Approov.fetchTokenAndWait(url)
        recordLastARC(result)
        log(.debug, "ApproovService: fetchToken: \(statusName(result.status))")
        try wrappingApproovError("fetchToken") {
            try getServiceMutator().handleFetchTokenResult(result)
        }
        return result.token
    }

    /**
     * Gets the signature for the given message. This uses an account specific message signing key that is
     * transmitted to the SDK after a successful fetch if the facility is enabled for the account. Note
     * that if the attestation failed then the signing key provided is actually random so that the
     * signature will be incorrect. An Approov token should always be included in the message
     * being signed and sent alongside this signature to prevent replay attacks. If no signature is
     * available, because there has been no prior fetch or the feature is not enabled, then an
     * ApproovError is thrown.
     *
     * @param message is the message whose content is to be signed
     * @return String of the base64 encoded message signature
     * @throws ApproovError if there was a problem
     */
    @available(*, deprecated, message: "Use getAccountMessageSignature or getInstallMessageSignature instead.")
    public static func getMessageSignature(message: String) throws -> String {
        guard let signature = getAccountMessageSignature(message: message) else {
            throw ApproovError.permanentError(message: "getMessageSignature: no signature available")
        }
        return signature
    }

    /**
     * Gets the account message signature for the given message. This uses an account specific
     * message signing key transmitted to the SDK after a successful fetch if the facility is
     * enabled for the account. Returns nil if no signature is available (no prior fetch, the
     * feature is not enabled, or the service layer is in bypass mode).
     */
    public static func getAccountMessageSignature(message: String) -> String? {
        if !isApproovEnabled() {
            logApproovUnavailable("getAccountMessageSignature")
            return nil
        }
        return Approov.getMessageSignature(message)
    }

    /**
     * Gets the install message signature for the given message. This uses an install specific
     * signing key. Returns nil if no signature is available (e.g. key pair generation is not
     * supported on the device) or if the service layer is in bypass mode.
     */
    public static func getInstallMessageSignature(message: String) -> String? {
        if !isApproovEnabled() {
            logApproovUnavailable("getInstallMessageSignature")
            return nil
        }
        return Approov.getInstallMessageSignature(message)
    }

    /**
     * Fetches a secure string with the given key. If newDef is not nil then a secure string for
     * the particular app instance may be defined. In this case the new value is returned as the
     * secure string. Use of an empty string for newDef removes the string entry. Note that this
     * call may require network transaction and thus may block for some time, so should not be called
     * from the UI thread. If the attestation fails for any reason then an exception is raised. Note
     * that the returned string should NEVER be cached by your app, you should call this function when
     * it is needed. If the fetch fails for any reason an exception is thrown with description. Exceptions
     * could be due to the feature not being enabled from the CLI tools (ApproovError.configurationError
     * type raised), a rejection throws an Approov.rejectionError type which might include additional
     * information regarding the failure reason. An ApproovError.networkingError exception should allow a
     * retry operation to be performed and finally if some other error occurs an Approov.permanentError
     * is raised.
     *
     * @param key is the secure string key to be looked up
     * @param newDef is any new definition for the secure string, or nil for lookup only
     * @return secure string (should not be cached by your app) or nil if it was not defined or an error ocurred
     * @throws exception with description of cause
     */
    public static func fetchSecureString(key: String, newDef: String?) throws -> String? {
        if !isApproovEnabled() {
            logApproovUnavailable("fetchSecureString")
            throw ApproovError.permanentError(message: "fetchSecureString: SDK not initialized")
        }
        // Determine the type of operation as the values themselves cannot be logged
        let type = newDef != nil ? "definition" : "lookup"
        let approovResult = Approov.fetchSecureStringAndWait(key, newDef)
        recordLastARC(approovResult)
        log(.info, "ApproovService: fetchSecureString: \(type): \(statusName(approovResult.status))")
        try wrappingApproovError("fetchSecureString \(type) for \(key)") {
            try getServiceMutator().handleFetchSecureStringResult(approovResult, operation: type, key: key)
        }
        return approovResult.secureString
    }

    /**
     * Fetches a custom JWT with the given payload. Note that this call will require network
     * transaction and thus will block for some time, so should not be called from the UI thread.
     * If the fetch fails for any reason an exception will be thrown. Exceptions could be due to
     * malformed JSON string provided (then a ApproovError.permanentError is raised), the feature not
     * being enabled from the CLI tools (ApproovError.configurationError type raised), a rejection throws
     * a ApproovError.rejectionError type which might include additional information regarding the failure
     * reason. An Approov.networkingError exception should allow a retry operation to be performed. Finally
     * if some other error occurs an Approov.permanentError is raised.
     *
     * @param payload is the marshaled JSON object for the claims to be included
     * @return custom JWT string
     * @throws exception with description of cause
     */
    public static func fetchCustomJWT(payload: String) throws -> String {
        if !isApproovEnabled() {
            logApproovUnavailable("fetchCustomJWT")
            throw ApproovError.permanentError(message: "fetchCustomJWT: SDK not initialized")
        }
        let approovResult = Approov.fetchCustomJWTAndWait(payload)
        recordLastARC(approovResult)
        log(.info, "ApproovService: fetchCustomJWT: \(statusName(approovResult.status))")
        try wrappingApproovError("fetchCustomJWT") {
            try getServiceMutator().handleFetchCustomJWTResult(approovResult)
        }
        return approovResult.token
    }

    /**
     * Performs a precheck to determine if the app will pass attestation. This requires secure
     * strings to be enabled for the account, although no strings need to be set up. This will
     * likely require network access so may take some time to complete. It may throw an exception
     * if the precheck fails or if there is some other problem. Exceptions could be due to
     * a rejection (throws a ApproovError.rejectionError) type which might include additional
     * information regarding the rejection reason. An ApproovError.networkingError exception should
     * allow a retry operation to be performed and finally if some other error occurs an
     * ApproovError.permanentError is raised.
     */
    public static func precheck() throws {
        if !isApproovEnabled() {
            logApproovUnavailable("precheck")
            throw ApproovError.permanentError(message: "precheck: SDK not initialized")
        }
        // Try to fetch a non-existent secure string in order to check for a rejection
        let approovResults = Approov.fetchSecureStringAndWait("precheck-dummy-key", nil)
        recordLastARC(approovResults)
        log(.debug, "ApproovService: precheck: \(statusName(approovResults.status))")
        try wrappingApproovError("precheck") {
            try getServiceMutator().handlePrecheckResult(approovResults)
        }
    }

    /**
     * Gets the Attestation Response Code (ARC) of the most recent token, secure string or custom JWT fetch
     * that this layer made, for a request or for a direct method. It makes no fetch of its own.
     * It returns an empty string if there was no fetch since initialization, if the last fetch had no ARC,
     * or if ARC is not enabled for the account.
     */
    public static func getLastARC() -> String {
        stateLock.withLock { _lastARC }
    }

    /**
     * Sets an install attributes token to be sent to the server and associated with this particular
     * app installation for future Approov token fetches. The token must be signed, within its
     * expiry time and bound to the correct device ID for it to be accepted by the server.
     * Calling this method ensures that the next call to fetch an Approov
     * token will not use a cached version, so that this information can be transmitted to the server.
     *
     * @param attrs is the signed JWT holding the new install attributes
     * @throws ApproovError if Approov protection is not enabled
     */
    public static func setInstallAttributes(_ attrs: String) throws {
        if !isApproovEnabled() {
            logApproovUnavailable("setInstallAttributes")
            throw ApproovError.permanentError(message: "setInstallAttributes: SDK not initialized")
        }
        Approov.setInstallAttrsInToken(attrs)
        log(.debug, "ApproovService: setInstallAttributes")
    }

    @available(*, deprecated, renamed: "setInstallAttributes(_:)")
    public static func setInstallAttributes(attrs: String) {
        try? setInstallAttributes(attrs)
    }

    /**
     * Gets the current time in milliseconds, adjusted to the Approov servers' clock by the SDK. It
     * requires Approov protection, like the other direct methods.
     */
    public static func getServerAdjustedCurrentTimeMS() throws -> Int64 {
        if !isApproovEnabled() {
            logApproovUnavailable("getServerAdjustedCurrentTimeMS")
            throw ApproovError.permanentError(message: "getServerAdjustedCurrentTimeMS: SDK not initialized")
        }
        return serverAdjustedTimeMS()
    }

    /**
     * The server adjusted time from the SDK. If the SDK gives no time, because it is not initialized, the device
     * clock is used and one warning is logged.
     */
    static func serverAdjustedTimeMS() -> Int64 {
        let time = Approov.getServerAdjustedCurrentTimeMS()
        if time > 0 {
            return time
        }
        let firstUse = stateLock.withLock { () -> Bool in
            defer { deviceClockWarned = true }
            return !deviceClockWarned
        }
        if firstUse {
            log(.warning, "ApproovService: the Approov servers' time is unavailable, using the device clock")
        }
        return Int64(Date().timeIntervalSince1970 * 1000)
    }

    /**
     * Gets the name of a fetch status as the Android SDK enum names it. The iOS SDK gives only prose
     * from Approov.string(from:), so the layer keeps this mirror. A status the mirror does not know keeps the
     * SDK prose.
     */
    static func statusName(_ status: ApproovTokenFetchStatus) -> String {
        switch status {
        case .success: return "SUCCESS"
        case .noNetwork: return "NO_NETWORK"
        case .mitmDetected: return "MITM_DETECTED"
        case .poorNetwork: return "POOR_NETWORK"
        case .noApproovService: return "NO_APPROOV_SERVICE"
        case .badURL: return "BAD_URL"
        case .unknownURL: return "UNKNOWN_URL"
        case .unprotectedURL: return "UNPROTECTED_URL"
        case .notInitialized: return "NOT_INITIALIZED"
        case .rejected: return "REJECTED"
        case .disabled: return "DISABLED"
        case .unknownKey: return "UNKNOWN_KEY"
        case .badKey: return "BAD_KEY"
        case .badPayload: return "BAD_PAYLOAD"
        case .internalError: return "INTERNAL_ERROR"
        @unknown default: return Approov.string(from: status)
        }
    }

    /**
     * Fetches the token for a request, bound to the value of the token binding header if the request carries it.
     * The SDK holds one binding value for the process, so the value is set and the token is fetched under
     * bindingLock, as otherwise two requests that bind different values can each get a token bound to the value
     * of the other. Requests without a binding value do not take the lock.
     */
    private static func fetchToken(for url: String, bindingValue: String?) -> ApproovTokenFetchResult {
        guard let bindingValue else {
            return Approov.fetchTokenAndWait(url)
        }
        bindingLock.lock()
        defer { bindingLock.unlock() }
        Approov.setDataHashInToken(bindingValue)
        return Approov.fetchTokenAndWait(url)
    }

    /**
     * Records the ARC of a fetch result as the most recent one. An empty ARC clears the earlier value,
     * because the ARC belongs to the last fetch.
     */
    private static func recordLastARC(_ result: ApproovTokenFetchResult) {
        stateLock.withLock { _lastARC = result.arc }
    }
}
