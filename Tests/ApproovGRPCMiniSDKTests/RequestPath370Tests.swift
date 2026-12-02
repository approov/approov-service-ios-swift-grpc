import XCTest
import CryptoKit
import NIOHPACK
@testable import ApproovGRPC
import Approov
import MiniSDKTestSupport

/// Tests of the 3.7 request contract: standard mutators, token decisions, secure strings, binding,
/// the last ARC, the server adjusted time and logging.
final class RequestPath370Tests: XCTestCase {
    private let accountID = "#test-account#mAxOF0ekJUOC36J5XWmVmVipOcUoEdMjhPSp2FVtyTo="
    private let targetHost = "grpc.example.com"
    private let targetURLString = "https://grpc.example.com"
    private let unprotectedHost = "unprotected.example.com"
    private let unprotectedURLString = "https://unprotected.example.com"

    override func setUpWithError() throws {
        try super.setUpWithError()
        try initializeService()
    }

    override func tearDown() {
        ApproovService.setServiceMutator(nil)
        ApproovService.logSink = nil
        MiniSDKAttesterProxyController.reset()
        ApproovService.resetForTesting()
        super.tearDown()
    }

    // MARK: - Helpers

    /// Initializes with the target host as an Approov API domain, plus any other scenario fields.
    private func initializeService(scenarioBody: String = "") throws {
        // the pins map lists the target host as an Approov API domain
        let domains = "\"protectedDomains\": [\"\(targetHost)\"], \"pins\": { \"public-key-sha256\": { \"\(targetHost)\": [] } }"
        let body = scenarioBody.isEmpty ? domains : "\(domains), \(scenarioBody)"
        let caseName = "request-path-\(UUID().uuidString.lowercased())"
        MiniSDKAttesterProxyController.reset()
        // a first initialization, so the SDK reads the pins of this scenario
        MiniSDKAttesterProxyController.resetSdkForTesting()
        MiniSDKAttesterProxyController.loadScenarioJSON("""
            { "activeCase": "\(caseName)", "cases": { "\(caseName)": { \(body) } } }
            """)
        ApproovService.resetForTesting()
        ApproovService.setLoggingLevel(.off)
        try ApproovService.initialize(config: accountID, comment: nil)
    }

    private func setDirective(_ json: String) {
        MiniSDKAttesterProxyController.setNextAttestationDirectiveJSON(json)
    }

    private func decide(_ hostname: String, tokenStatus: String? = nil, secureStringStatus: String? = nil,
                        mutator: ApproovServiceMutator? = nil, useStatus: Bool = false,
                        headers: HPACKHeaders = [:]) -> ApproovUpdateResponse {
        ApproovService.setServiceMutator(mutator)
        ApproovService.setUseApproovStatusIfNoToken(shouldUse: useStatus)
        if let tokenStatus {
            setDirective(#"{ "operation": "fetchApproovToken", "response": { "status": "\#(tokenStatus)" } }"#)
        }
        if let secureStringStatus {
            setDirective(#"{ "operation": "fetchSecureString", "response": { "status": "\#(secureStringStatus)" } }"#)
        }
        return ApproovService.updateRequestWithApproov(request: ApproovRequest(
            hostname: hostname, headers: headers, path: "/echo.Echo/Get", usesTLS: true))
    }

    private func captureLogs(level: ApproovLogLevel, _ body: () throws -> Void) rethrows -> [(ApproovLogLevel, String)] {
        let lock = NSLock()
        var lines: [(ApproovLogLevel, String)] = []
        ApproovService.logSink = { lineLevel, line in
            lock.lock()
            lines.append((lineLevel, line))
            lock.unlock()
        }
        ApproovService.setLoggingLevel(level)
        defer {
            ApproovService.logSink = nil
            ApproovService.setLoggingLevel(.off)
        }
        try body()
        lock.lock()
        defer { lock.unlock() }
        return lines
    }

    private func decodeJWTBody(_ jwt: String) -> [String: Any]? {
        let parts = jwt.components(separatedBy: ".")
        guard parts.count == 3 else { return nil }
        var base64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 = base64.padding(toLength: base64.count + 4 - remainder, withPad: "=", startingAt: 0)
        }
        guard let data = Data(base64Encoded: base64) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any]
    }

    private func sha256Base64(_ value: String) -> String {
        Data(SHA256.hash(data: Data(value.utf8))).base64EncodedString()
    }

    // MARK: - Standard mutators

    func testDefaultMutatorIsCloseFailure() {
        XCTAssertTrue(ApproovService.getServiceMutator() is ApproovCloseFailureMutator)
        ApproovService.setServiceMutator(.ALWAYS_PROCEED)
        XCTAssertTrue(ApproovService.getServiceMutator() is ApproovAlwaysProceedMutator)
        ApproovService.setServiceMutator(nil)
        XCTAssertTrue(ApproovService.getServiceMutator() is ApproovCloseFailureMutator, "nil restores DEFAULT")
        XCTAssertTrue(ApproovCloseFailureMutator.DEFAULT is ApproovCloseFailureMutator, "DEFAULT is CLOSE_FAILURE")
    }

    func testTokenDecisionTablesForAListedHost() throws {
        let network = ["NO_NETWORK", "POOR_NETWORK", "MITM_DETECTED"]
        let fatal = ["BAD_URL", "NOT_INITIALIZED", "REJECTED", "DISABLED", "UNKNOWN_KEY", "BAD_KEY", "BAD_PAYLOAD", "INTERNAL_ERROR"]
        let mutators: [(String, ApproovServiceMutator)] = [("CLOSE_FAILURE", ApproovCloseFailureMutator.CLOSE_FAILURE),
                                                           ("ALWAYS_PROCEED", ApproovAlwaysProceedMutator.ALWAYS_PROCEED)]
        for (name, mutator) in mutators {
            for useStatus in [false, true] {
                for status in ["NO_APPROOV_SERVICE"] + network + fatal {
                    let row = "\(name) useStatus=\(useStatus) \(status)"
                    let response = decide(targetURLString, tokenStatus: status, mutator: mutator, useStatus: useStatus)
                    let aborts = name == "CLOSE_FAILURE" && (fatal.contains(status) || (network.contains(status) && !useStatus))
                    if aborts {
                        if network.contains(status) {
                            guard case ApproovError.networkingError? = response.error else {
                                XCTFail("\(row): \(String(describing: response.error))")
                                continue
                            }
                            XCTAssertEqual(response.decision, .ShouldRetry, row)
                        } else {
                            guard case ApproovError.permanentError(let message)? = response.error else {
                                XCTFail("\(row): \(String(describing: response.error))")
                                continue
                            }
                            XCTAssertEqual(response.decision, .ShouldFail, row)
                            XCTAssertEqual(message, "Approov token fetch for \(targetURLString): \(status)", row)
                        }
                    } else {
                        XCTAssertEqual(response.decision, .ShouldProceed, row)
                        XCTAssertNil(response.error, row)
                        XCTAssertEqual(response.request.headers.first(name: "Approov-Token"), useStatus ? status : "", row)
                    }
                }
                for status in ["UNKNOWN_URL", "UNPROTECTED_URL"] {
                    let response = decide(targetURLString, tokenStatus: status, mutator: mutator, useStatus: useStatus)
                    XCTAssertEqual(response.decision, .ShouldProceed, status)
                    XCTAssertNil(response.request.headers.first(name: "Approov-Token"), "\(name) \(status): no token header")
                }
                let success = decide(targetURLString, mutator: mutator, useStatus: useStatus)
                XCTAssertFalse(try XCTUnwrap(success.request.headers.first(name: "Approov-Token")).isEmpty, "\(name) SUCCESS")
            }
        }
    }

    func testFailureForAHostThatIsNotListedGoesOutUntouched() {
        for mutator in [ApproovCloseFailureMutator.CLOSE_FAILURE as ApproovServiceMutator,
                        ApproovAlwaysProceedMutator.ALWAYS_PROCEED] {
            for status in ["NO_NETWORK", "REJECTED", "NO_APPROOV_SERVICE"] {
                let response = decide(unprotectedURLString, tokenStatus: status, mutator: mutator, useStatus: true)
                XCTAssertEqual(response.decision, .ShouldProceed, "\(mutator) \(status)")
                XCTAssertNil(response.error)
                XCTAssertNil(response.request.headers.first(name: "Approov-Token"), "\(mutator) \(status): untouched")
            }
        }
        // control: the same failure for the listed host fails the request
        let listed = decide(targetURLString, tokenStatus: "REJECTED")
        XCTAssertEqual(listed.decision, .ShouldFail)
    }

    func testListedHostIsMatchedRegardlessOfCaseSchemeAndTrailingDot() {
        for hostname in ["GRPC.Example.COM", "grpc.example.com.", "https://grpc.example.com", "grpc.example.com:443"] {
            XCTAssertTrue(ApproovService.isListedHost(hostname), hostname)
        }
        XCTAssertFalse(ApproovService.isListedHost(unprotectedHost))
    }

    private struct ThrowingFetchMutator: ApproovServiceMutator {
        let error: Error
        func handleInterceptorFetchTokenResult(_ approovResults: ApproovTokenFetchResult, url: String) throws -> Bool {
            throw error
        }
    }

    func testAnAppThrowAbortsEvenAHostThatIsNotListed() {
        struct AppError: Error {}
        let response = decide(unprotectedURLString, tokenStatus: "NO_NETWORK", mutator: ThrowingFetchMutator(error: AppError()))
        XCTAssertEqual(response.decision, .ShouldFail)
        guard case ApproovError.permanentError? = response.error else {
            return XCTFail("an app error is an ApproovError.permanentError, got \(String(describing: response.error))")
        }
    }

    func testTokenPrefixThatAHeaderCannotCarryIsAConfigurationError() {
        ApproovService.setTokenHeader(header: "Authorization", prefix: "Bearer\n")
        let response = decide(targetURLString)
        XCTAssertEqual(response.decision, .ShouldFail)
        guard case ApproovError.configurationError(let message)? = response.error else {
            return XCTFail("expected configurationError, got \(String(describing: response.error))")
        }
        XCTAssertFalse(message.contains("Bearer\n"), "the message never quotes the value")
    }

    // MARK: - Secure strings

    private func secureStringScenario() throws {
        try initializeService(scenarioBody: """
            "noApproovTokenDomains": ["\(unprotectedHost)"],
            "initialSecureStrings": { "header-key": "header-secret" }
            """)
        ApproovService.addSubstitutionHeader(header: "Api-Key", prefix: "Bearer ")
    }

    func testSecureStringStatusIsWrittenIntoThePlaceholder() throws {
        try secureStringScenario()
        let success = decide(targetURLString, headers: ["Api-Key": "Bearer header-key"])
        XCTAssertEqual(success.request.headers.first(name: "Api-Key"), "Bearer header-secret")
        let unknown = decide(targetURLString, headers: ["Api-Key": "Bearer no-such-key"])
        XCTAssertEqual(unknown.request.headers.first(name: "Api-Key"), "Bearer no-such-key", "UNKNOWN_KEY leaves the value")
        XCTAssertNil(unknown.error)
        for status in ["REJECTED", "NO_NETWORK", "INTERNAL_ERROR"] {
            let response = decide(targetURLString, secureStringStatus: status, headers: ["Api-Key": "Bearer header-key"])
            XCTAssertEqual(response.decision, .ShouldProceed, status)
            XCTAssertEqual(response.request.headers.first(name: "Api-Key"), "Bearer \(status)", status)
            XCTAssertFalse(try XCTUnwrap(response.request.headers.first(name: "Approov-Token")).isEmpty, "token present")
        }
    }

    func testSecureStringLogLineShowsTheRejectionReasons() throws {
        try secureStringScenario()
        let headers: HPACKHeaders = ["Api-Key": "Bearer header-key"]
        let lines = captureLogs(level: .debug) {
            setDirective(#"""
                { "operation": "fetchSecureString",
                  "response": { "status": "REJECTED", "arc": "SUBSTARC", "rejectionReasons": "reason-a,reason-b" } }
                """#)
            _ = decide(targetURLString, headers: headers)
            _ = decide(targetURLString, headers: headers)
        }
        let substitution = lines.filter { $0.1.contains("header substitution: Api-Key") }
        XCTAssertEqual(substitution.count, 2, "\(lines.map { $0.1 })")
        XCTAssertEqual(substitution.first?.0, .debug)
        XCTAssertTrue(substitution.first?.1.hasSuffix("REJECTED, ARC: SUBSTARC, reasons: reason-a,reason-b") == true,
                      "\(substitution.map { $0.1 })")
        XCTAssertFalse(substitution.last?.1.contains("reasons:") == true, "no reasons, no reasons field")
    }

    func testNoSecureStringWithoutAProtectedChannel() throws {
        try secureStringScenario()
        let headers: HPACKHeaders = ["Api-Key": "Bearer header-key"]
        MiniSDKAttesterProxyController.clearCallLog()
        let failure = decide(targetURLString, tokenStatus: "NO_NETWORK", mutator: ApproovAlwaysProceedMutator.ALWAYS_PROCEED,
                             headers: headers)
        XCTAssertEqual(failure.request.headers.first(name: "Api-Key"), "Bearer header-key")
        let unknownURL = decide(targetURLString, tokenStatus: "UNKNOWN_URL", headers: headers)
        XCTAssertEqual(unknownURL.request.headers.first(name: "Api-Key"), "Bearer header-key")
        XCTAssertFalse(MiniSDKAttesterProxyController.callLog().contains { $0.hasPrefix("fetchSecureString") },
                       "no secure string is fetched there")
    }

    func testSecretsOnlyAPIGetsSecureStringsAndNoToken() throws {
        try secureStringScenario()
        let response = decide(unprotectedURLString, headers: ["Api-Key": "Bearer header-key"])
        XCTAssertEqual(response.decision, .ShouldProceed)
        XCTAssertEqual(response.request.headers.first(name: "Api-Key"), "Bearer header-secret")
        XCTAssertNil(response.request.headers.first(name: "Approov-Token"))
        XCTAssertNil(response.request.headers.first(name: "Approov-TraceID"))
    }

    // MARK: - Binding

    func testConcurrentRequestsEachGetATokenBoundToTheirOwnValue() throws {
        ApproovService.bindHeader = "Authorization"
        let count = 10
        let lock = NSLock()
        for round in 0..<10 {
            var tokens = [String?](repeating: nil, count: count)
            DispatchQueue.concurrentPerform(iterations: count) { index in
                let request = ApproovRequest(hostname: targetURLString,
                                             headers: ["Authorization": "Bearer value-\(round)-\(index)"], usesTLS: true)
                let token = ApproovService.updateRequestWithApproov(request: request).request.headers.first(name: "Approov-Token")
                lock.lock()
                tokens[index] = token
                lock.unlock()
            }
            for index in 0..<count {
                let value = "Bearer value-\(round)-\(index)"
                let token = try XCTUnwrap(tokens[index], "no token for \(value)")
                XCTAssertEqual(decodeJWTBody(token)?["pay"] as? String, sha256Base64(value), value)
            }
        }
    }

    func testTheBindingHeaderIsFoundWithoutRegardToCase() throws {
        ApproovService.bindHeader = "authorization"
        let request = ApproovRequest(hostname: targetURLString, headers: ["Authorization": "Bearer mixed-case"], usesTLS: true)
        let token = try XCTUnwrap(ApproovService.updateRequestWithApproov(request: request).request.headers.first(name: "Approov-Token"))
        XCTAssertEqual(decodeJWTBody(token)?["pay"] as? String, sha256Base64("Bearer mixed-case"))
    }

    // MARK: - Fetch state

    func testGetLastARCMakesNoFetchAndReturnsTheLastFetchARC() throws {
        XCTAssertEqual(ApproovService.getLastARC(), "", "no fetch since initialization")
        MiniSDKAttesterProxyController.clearCallLog()
        _ = ApproovService.getLastARC()
        XCTAssertEqual(MiniSDKAttesterProxyController.callLog(), [], "getLastARC must not fetch")

        setDirective(#"{ "operation": "fetchApproovToken", "response": { "status": "REJECTED", "arc": "TESTARC123" } }"#)
        XCTAssertThrowsError(try ApproovService.fetchToken(url: targetURLString))
        XCTAssertEqual(ApproovService.getLastARC(), "TESTARC123")
    }

    func testStatusNamesAreTheSDKEnumNames() {
        let expected: [(ApproovTokenFetchStatus, String)] = [
            (.success, "SUCCESS"), (.noNetwork, "NO_NETWORK"), (.mitmDetected, "MITM_DETECTED"),
            (.poorNetwork, "POOR_NETWORK"), (.noApproovService, "NO_APPROOV_SERVICE"), (.badURL, "BAD_URL"),
            (.unknownURL, "UNKNOWN_URL"), (.unprotectedURL, "UNPROTECTED_URL"), (.notInitialized, "NOT_INITIALIZED"),
            (.rejected, "REJECTED"), (.disabled, "DISABLED"), (.unknownKey, "UNKNOWN_KEY"), (.badKey, "BAD_KEY"),
            (.badPayload, "BAD_PAYLOAD"), (.internalError, "INTERNAL_ERROR")
        ]
        for (status, name) in expected {
            XCTAssertEqual(ApproovService.statusName(status), name)
        }
    }

    func testDirectMethodMessagesUseStatusNames() {
        setDirective(#"{ "operation": "fetchApproovToken", "response": { "status": "REJECTED" } }"#)
        XCTAssertThrowsError(try ApproovService.fetchToken(url: targetURLString)) { error in
            guard case let ApproovError.permanentError(message) = error else {
                return XCTFail("Expected permanentError, got \(error)")
            }
            XCTAssertEqual(message, "fetchToken: REJECTED")
        }
    }

    func testGetServerAdjustedCurrentTimeMS() throws {
        MiniSDKAttesterProxyController.setServerTimeOffsetMS(60_000)
        defer { MiniSDKAttesterProxyController.setServerTimeOffsetMS(0) }
        let deviceNowMS = Int64(Date().timeIntervalSince1970 * 1000)
        XCTAssertLessThan(abs(try ApproovService.getServerAdjustedCurrentTimeMS() - (deviceNowMS + 60_000)), 5_000)
        ApproovService.resetForTesting()
        try ApproovService.initialize(config: "", comment: nil)
        XCTAssertThrowsError(try ApproovService.getServerAdjustedCurrentTimeMS()) { error in
            guard case let ApproovError.permanentError(message) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(message, "getServerAdjustedCurrentTimeMS: SDK not initialized")
        }
    }

    // MARK: - Shared names and initialization

    func testInitializeResetsConfigurationButKeepsTheLoggingLevel() throws {
        ApproovService.setTokenHeader(header: "X-Custom", prefix: "Bearer ")
        ApproovService.setTraceIDHeader(header: nil)
        ApproovService.setUseApproovStatusIfNoToken(shouldUse: true)
        ApproovService.bindHeader = "Authorization"
        ApproovService.addSubstitutionHeader(header: "Api-Key", prefix: nil)
        ApproovService.addExclusionURLRegex(urlRegex: "^https://excluded")
        ApproovService.setServiceMutator(.ALWAYS_PROCEED)
        setDirective(#"{ "operation": "fetchApproovToken", "response": { "status": "REJECTED", "arc": "RESETARC" } }"#)
        _ = try? ApproovService.fetchToken(url: targetURLString)
        XCTAssertEqual(ApproovService.getLastARC(), "RESETARC", "control: an ARC is recorded")
        ApproovService.setLoggingLevel(.warning)

        try ApproovService.initialize(config: accountID, comment: nil)

        XCTAssertEqual(ApproovService.getTokenHeader(), "Approov-Token")
        XCTAssertEqual(ApproovService.getTokenPrefix(), "")
        XCTAssertEqual(ApproovService.getTraceIDHeader(), "Approov-TraceID")
        XCTAssertFalse(ApproovService.getUseApproovStatusIfNoToken())
        XCTAssertEqual(ApproovService.bindHeader, "")
        XCTAssertTrue(ApproovService.getSubstitutionHeaders().isEmpty)
        XCTAssertTrue(ApproovService.getExclusionURLRegexs().isEmpty)
        XCTAssertTrue(ApproovService.getServiceMutator() is ApproovCloseFailureMutator)
        XCTAssertEqual(ApproovService.getLastARC(), "")
        XCTAssertEqual(ApproovService.logLevel, .warning, "initialize keeps the logging level")
    }

    func testEnabledStatesInBypassMode() throws {
        XCTAssertTrue(ApproovService.isApproovServiceEnabled())
        XCTAssertTrue(ApproovService.isApproovProtectionEnabled())
        ApproovService.resetForTesting()
        try ApproovService.initialize(config: "", comment: nil)
        XCTAssertTrue(ApproovService.isApproovServiceEnabled(), "bypass mode processes requests")
        XCTAssertFalse(ApproovService.isApproovProtectionEnabled(), "bypass mode adds no protection")
    }

    func testCustomTokenHeaderAndPrefix() throws {
        ApproovService.setTokenHeader(header: "Authorization", prefix: "Bearer ")
        let response = decide(targetURLString)
        let value = try XCTUnwrap(response.request.headers.first(name: "Authorization"))
        XCTAssertTrue(value.hasPrefix("Bearer ") && value.count > "Bearer ".count, value)
        XCTAssertNil(response.request.headers.first(name: "Approov-Token"))
    }

    // MARK: - Logging

    func testLoggingOffSilencesTheLayer() {
        let lines = captureLogs(level: .off) {
            _ = decide(targetURLString)
            _ = decide(unprotectedURLString, tokenStatus: "REJECTED")
        }
        XCTAssertTrue(lines.isEmpty, "OFF must silence the layer: \(lines)")
    }

    func testTokenLineIsDebugOnly() {
        let infoLines = captureLogs(level: .info) { _ = decide(targetURLString) }
        XCTAssertFalse(infoLines.contains { $0.1.contains("update headers") }, "the token line is DEBUG only")
        let debugLines = captureLogs(level: .debug) { _ = decide(targetURLString) }
        XCTAssertTrue(debugLines.contains { $0.0 == .debug && $0.1.contains("update headers") }, "control: token line at DEBUG")
    }
}
