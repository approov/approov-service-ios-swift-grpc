import XCTest
import NIOHPACK
@testable import ApproovGRPC
import Approov
import MiniSDKTestSupport

/// Tests of message signing: one signature per algorithm, the combined signer, the signed clock,
/// the signed authority and the logging of a signature that cannot be produced.
final class Signing370Tests: XCTestCase {
    private let accountID = "#test-account#mAxOF0ekJUOC36J5XWmVmVipOcUoEdMjhPSp2FVtyTo="
    private let targetHost = "grpc.example.com"
    private let targetURLString = "https://grpc.example.com"
    private let unprotectedURLString = "https://unprotected.example.com"
    private let path = "/echo.Echo/Get"

    override func setUpWithError() throws {
        try super.setUpWithError()
        try initializeService()
    }

    override func tearDown() {
        ApproovService.setServiceMutator(nil)
        ApproovService.logSink = nil
        MiniSDKAttesterProxyController.setServerTimeOffsetMS(0)
        MiniSDKAttesterProxyController.reset()
        ApproovService.resetForTesting()
        super.tearDown()
    }

    // MARK: - Helpers

    /// Initializes with the given hosts as protected Approov API domains, spelled as given.
    private func initializeService(protectedHosts: [String]? = nil) throws {
        let hosts = protectedHosts ?? [targetHost]
        let domains = hosts.map { "\"\($0)\"" }.joined(separator: ", ")
        let pins = hosts.map { "\"\($0)\": []" }.joined(separator: ", ")
        let caseName = "signing-\(UUID().uuidString.lowercased())"
        MiniSDKAttesterProxyController.reset()
        // a first initialization, so the SDK reads the pins of this scenario
        MiniSDKAttesterProxyController.resetSdkForTesting()
        MiniSDKAttesterProxyController.loadScenarioJSON("""
            { "activeCase": "\(caseName)", "cases": { "\(caseName)": { "protectedDomains": [\(domains)], "pins": { "public-key-sha256": { \(pins) } } } } }
            """)
        ApproovService.resetForTesting()
        ApproovService.setLoggingLevel(.off)
        try ApproovService.initialize(config: accountID, comment: nil)
    }

    private func decide(_ hostname: String, tokenStatus: String? = nil, mutator: ApproovServiceMutator? = nil,
                        headers: HPACKHeaders = [:]) -> ApproovUpdateResponse {
        ApproovService.setServiceMutator(mutator)
        if let tokenStatus {
            MiniSDKAttesterProxyController.setNextAttestationDirectiveJSON(
                #"{ "operation": "fetchApproovToken", "response": { "status": "\#(tokenStatus)" } }"#)
        }
        return ApproovService.updateRequestWithApproov(request: ApproovRequest(
            hostname: hostname, headers: headers, path: path, usesTLS: true))
    }

    private func signer(_ configure: (SignatureParametersFactory) -> Void = { _ in }) -> ApproovDefaultMessageSigning {
        let factory = ApproovDefaultMessageSigning.generateDefaultSignatureParametersFactory()
        configure(factory)
        return ApproovDefaultMessageSigning().setDefaultFactory(factory)
    }

    private func signatureMemberNames(_ request: ApproovRequest) -> [String] {
        guard let header = request.headers.first(name: "Signature") else { return [] }
        return header.split(separator: ",").compactMap { member in
            member.split(separator: "=", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces) }
        }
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

    private func levels(_ lines: [(ApproovLogLevel, String)], containing text: String) -> [ApproovLogLevel] {
        return lines.filter { $0.1.contains(text) }.map { $0.0 }
    }

    private func provider(_ hostname: String, path: String? = "/echo.Echo/Get") -> ApproovGRPCComponentProvider {
        return ApproovGRPCComponentProvider(request: ApproovRequest(hostname: hostname, headers: [:], path: path, usesTLS: true))
    }

    // MARK: - Signing states and members

    func testSigningStates() throws {
        XCTAssertNil(decide(targetURLString).request.headers.first(name: "Signature"), "off out of the box")

        let install = decide(targetURLString, mutator: signer())
        let installSignature = try XCTUnwrap(install.request.headers.first(name: "Signature"))
        XCTAssertTrue(installSignature.hasPrefix("install=:"))
        XCTAssertFalse(installSignature.contains("account="), "the default factory gives install only")

        let both = decide(targetURLString, mutator: signer { $0.setUseInstallAndAccountMessageSigning() })
        let bothSignature = try XCTUnwrap(both.request.headers.first(name: "Signature"))
        let bothInput = try XCTUnwrap(both.request.headers.first(name: "Signature-Input"))
        XCTAssertTrue(bothSignature.contains("install=:") && bothSignature.contains("account=:"), bothSignature)
        XCTAssertTrue(bothInput.contains("alg=\"ecdsa-p256-sha256\"") && bothInput.contains("alg=\"hmac-sha256\""), bothInput)
        XCTAssertEqual(both.request.headers["Signature"].count, 1, "one Signature header carries both members")
        XCTAssertEqual(both.request.headers["Signature-Input"].count, 1)
    }

    func testOneMemberFailsOpen() throws {
        let noInstall = signer { $0.setUseInstallAndAccountMessageSigning() }
            .setInstallMessageSignatureProviderForTesting { _ in "not-base64" }
        let response = decide(targetURLString, mutator: noInstall)
        XCTAssertEqual(response.decision, .ShouldProceed, String(describing: response.error))
        let signature = try XCTUnwrap(response.request.headers.first(name: "Signature"), "the account member still signs")
        XCTAssertTrue(signature.hasPrefix("account=:"))
        XCTAssertFalse(signature.contains("install="))
        XCTAssertFalse(try XCTUnwrap(response.request.headers.first(name: "Signature-Input")).contains("install="))
    }

    func testNoMemberSendsUnsignedAndStripsEarlierSignatureHeaders() throws {
        let none = signer { $0.setUseInstallAndAccountMessageSigning() }
            .setInstallMessageSignatureProviderForTesting { _ in "not-base64" }
            .setAccountMessageSignatureProviderForTesting { _ in "not-base64" }
        let headers: HPACKHeaders = ["Signature": "old=:AAAA:", "Signature-Input": "old=()",
                                     "Signature-Base-Digest": "sha-256=:AAAA:", "Content-Digest": "sha-256=:AAAA:"]
        let response = decide(targetURLString, mutator: none, headers: headers)
        XCTAssertEqual(response.decision, .ShouldProceed, String(describing: response.error))
        XCTAssertNotNil(response.request.headers.first(name: "Approov-Token"))
        for field in ["Signature", "Signature-Input", "Signature-Base-Digest", "Content-Digest"] {
            XCTAssertNil(response.request.headers.first(name: field), field)
        }
    }

    func testFailureThatProceedsIsSigned() throws {
        let response = decide(targetURLString, tokenStatus: "NO_NETWORK",
                              mutator: ApproovDefaultMessageSigning.combined(decisions: .ALWAYS_PROCEED))
        XCTAssertEqual(response.decision, .ShouldProceed, String(describing: response.error))
        XCTAssertEqual(response.request.headers.first(name: "Approov-Token"), "")
        XCTAssertTrue(try XCTUnwrap(response.request.headers.first(name: "Signature-Input")).contains("\"approov-token\""))
    }

    func testRequestWithoutTheLayersTokenIsNotSigned() {
        let response = decide(unprotectedURLString, mutator: signer(),
                              headers: ["Approov-Token": "set-by-the-app"])
        XCTAssertNil(response.request.headers.first(name: "Signature"), "a request the layer added no token to is never signed")
        XCTAssertNil(response.request.headers.first(name: "Signature-Input"))
    }

    func testUnsupportedAlgorithmFailsWithAPermanentError() throws {
        final class UnsupportedAlgFactory: SignatureParametersFactory {
            override func buildSignatureParameters(provider: ApproovGRPCComponentProvider,
                                                   changes: ApproovRequestMutations) throws -> SignatureParameters {
                let params = try super.buildSignatureParameters(provider: provider, changes: changes)
                params.setAlg("unsupported-alg")
                return params
            }
        }
        ApproovService.setServiceMutator(ApproovDefaultMessageSigning().setDefaultFactory(UnsupportedAlgFactory()))
        XCTAssertThrowsError(try ApproovService.updateRequestHeaders(headers: [:], hostname: targetURLString, path: path, usesTLS: true)) { error in
            guard case let ApproovError.permanentError(message) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(message.contains("Unsupported algorithm identifier: unsupported-alg"), message)
        }
    }

    func testRequiredBodyDigestFailsWithAPermanentError() throws {
        // gRPC has no body to digest, so a required digest cannot be produced
        let required = signer { _ = try? $0.setBodyDigestConfig(ApproovDefaultMessageSigning.DIGEST_SHA256, required: true) }
        ApproovService.setServiceMutator(required)
        XCTAssertThrowsError(try ApproovService.updateRequestHeaders(headers: [:], hostname: targetURLString, path: path, usesTLS: true)) { error in
            guard case ApproovError.permanentError = error else { return XCTFail("\(error)") }
        }
        // an optional digest is left out and the request is signed
        let optional = signer { _ = try? $0.setBodyDigestConfig(ApproovDefaultMessageSigning.DIGEST_SHA256, required: false) }
        let response = decide(targetURLString, mutator: optional)
        XCTAssertNotNil(response.request.headers.first(name: "Signature"))
        XCTAssertNil(response.request.headers.first(name: "Content-Digest"))
    }

    // MARK: - Clock, authority and host factories

    private func signatureCreated(_ response: ApproovUpdateResponse) throws -> Int64 {
        let input = try XCTUnwrap(response.request.headers.first(name: "Signature-Input"))
        let range = try XCTUnwrap(input.range(of: #"created=(\d+)"#, options: .regularExpression))
        return try XCTUnwrap(Int64(input[range].dropFirst("created=".count)))
    }

    func testSignatureTimesFollowTheServerAdjustedClock() throws {
        MiniSDKAttesterProxyController.setServerTimeOffsetMS(3_600_000)
        let response = decide(targetURLString, mutator: signer())
        let created = try signatureCreated(response)
        let deviceNow = Int64(Date().timeIntervalSince1970)
        XCTAssertLessThan(abs(created - (deviceNow + 3600)), 10, "created follows the server adjusted time")
        let input = try XCTUnwrap(response.request.headers.first(name: "Signature-Input"))
        XCTAssertTrue(input.contains("expires=\(created + 15)"), "expires is created plus the lifetime")
    }

    func testAuthorityIsLowercaseWithoutAPort() {
        XCTAssertEqual(provider("Example.COM").getAuthority(), "example.com")
        XCTAssertEqual(provider("https://Example.COM:8443").getAuthority(), "example.com", "grpc-swift sends no port")
        XCTAssertEqual(provider("example.com:443").getAuthority(), "example.com", "default port left out")
        XCTAssertEqual(provider("https://example.com:443").getAuthority(), "example.com")
        XCTAssertEqual(provider("https://example.com:8443/x").getAuthority(), "example.com")
    }

    func testTargetUriLeavesOutThePort() {
        XCTAssertEqual(provider("api.example.com:443").getTargetUri(), "https://api.example.com/echo.Echo/Get")
        XCTAssertEqual(provider("https://API.example.com:443").getTargetUri(), "https://api.example.com/echo.Echo/Get")
        XCTAssertEqual(provider("api.example.com:8443").getTargetUri(), "https://api.example.com/echo.Echo/Get")
        XCTAssertEqual(provider("api.example.com", path: nil).getTargetUri(), "https://api.example.com")
    }

    func testQueryIsAQuestionMarkForARequestWithNoQuery() {
        // RFC 9421 section 2.2.7: the value is "?" when the request has no query
        XCTAssertEqual(provider("api.example.com").getQuery(), "?")
        XCTAssertEqual(provider("api.example.com", path: nil).getQuery(), "?")
        XCTAssertEqual(provider("api.example.com").getRequestTarget(), "/echo.Echo/Get")
        XCTAssertNil(provider("api.example.com").getQueryParam(name: "a"))
    }

    func testSignatureBaseHasTheQueryLine() throws {
        let params = SignatureParameters()
            .addComponentIdentifier(ApproovGRPCComponentProvider.DC_METHOD)
            .addComponentIdentifier(ApproovGRPCComponentProvider.DC_QUERY)
        let base = try SignatureBaseBuilder(sigParams: params, ctx: provider("api.example.com")).createSignatureBase()
        let lines = base.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.first, "\"@method\": POST")
        XCTAssertEqual(lines.dropFirst().first, "\"@query\": ?")
    }

    func testPortParameterIsNotInTheSignedAuthority() {
        func provider(_ hostname: String, port: Int?) -> ApproovGRPCComponentProvider {
            return ApproovGRPCComponentProvider(request: ApproovRequest(hostname: hostname, headers: [:], path: path, port: port, usesTLS: true))
        }
        XCTAssertEqual(provider("api.example.com", port: 8443).getTargetUri(), "https://api.example.com/echo.Echo/Get")
        XCTAssertEqual(provider("API.example.com", port: 8443).getAuthority(), "api.example.com")
        XCTAssertEqual(provider("api.example.com", port: 443).getTargetUri(), "https://api.example.com/echo.Echo/Get")
        XCTAssertEqual(provider("api.example.com:9443", port: 8443).getAuthority(), "api.example.com")
        XCTAssertEqual(provider("[::1]", port: 8443).getAuthority(), "[::1]")
        XCTAssertEqual(provider("[::1]:443", port: nil).getAuthority(), "[::1]")
    }

    func testIPv6HostWithoutBracketsGetsBracketsInTheAuthority() {
        func provider(_ hostname: String, port: Int?) -> ApproovGRPCComponentProvider {
            return ApproovGRPCComponentProvider(request: ApproovRequest(hostname: hostname, headers: [:], path: path,
                                                                        port: port, usesTLS: true))
        }
        XCTAssertEqual(provider("::1", port: 8443).getAuthority(), "[::1]")
        XCTAssertEqual(provider("::1", port: nil).getAuthority(), "[::1]")
        XCTAssertEqual(provider("::1", port: 443).getAuthority(), "[::1]")
        XCTAssertEqual(provider("2001:db8::1", port: 8443).getAuthority(), "[2001:db8::1]")
        XCTAssertEqual(provider("2001:db8::1", port: nil).getAuthority(), "[2001:db8::1]")
        XCTAssertEqual(provider("::1", port: 8443).getTargetUri(), "https://[::1]/echo.Echo/Get")
    }

    func testHostFactoryMatchesTheNormalisedHost() throws {
        let accountOnly = ApproovDefaultMessageSigning.generateDefaultSignatureParametersFactory().setUseAccountMessageSigning()
        let signing = ApproovDefaultMessageSigning()
            .setDefaultFactory(ApproovDefaultMessageSigning.generateDefaultSignatureParametersFactory())
            .putHostFactory(hostName: targetHost.uppercased() + ".", factory: accountOnly)
        let response = decide(targetURLString, mutator: signing)
        XCTAssertTrue(try XCTUnwrap(response.request.headers.first(name: "Signature")).hasPrefix("account=:"))
        let schemeAndPort = ApproovDefaultMessageSigning()
            .setDefaultFactory(ApproovDefaultMessageSigning.generateDefaultSignatureParametersFactory())
            .putHostFactory(hostName: "https://" + targetHost.uppercased() + ":443", factory: accountOnly)
        let other = decide(targetURLString, mutator: schemeAndPort)
        XCTAssertTrue(try XCTUnwrap(other.request.headers.first(name: "Signature")).hasPrefix("account=:"))
    }

    // A request host in mixed case finds the host factory with a lowercase key. The test SDK
    // matches protected domains with case and gives a token only for a URL with a scheme, so the
    // scenario lists the host in the same spelling and the request uses https.
    func testMixedCaseRequestHostFindsTheHostFactory() throws {
        let mixedCaseHost = "GRPC.Example.COM"
        try initializeService(protectedHosts: [mixedCaseHost])
        let accountOnly = ApproovDefaultMessageSigning.generateDefaultSignatureParametersFactory().setUseAccountMessageSigning()
        let signing = ApproovDefaultMessageSigning()
            .setDefaultFactory(ApproovDefaultMessageSigning.generateDefaultSignatureParametersFactory())
            .putHostFactory(hostName: targetHost, factory: accountOnly)
        let response = decide("https://\(mixedCaseHost)", mutator: signing)
        XCTAssertNotNil(response.request.headers.first(name: "Approov-Token"), "the SDK protects this spelling")
        XCTAssertTrue(try XCTUnwrap(response.request.headers.first(name: "Signature")).hasPrefix("account=:"))
    }

    // MARK: - Signer under the decisions of another mutator

    private func markedFactory() -> SignatureParametersFactory {
        return ApproovDefaultMessageSigning.generateDefaultSignatureParametersFactory().addOptionalHeaders(["X-Mutator"])
    }

    func testEachDecisionHookIsDelegated() throws {
        let recording = RecordingDecisions()
        let signing = ApproovDefaultMessageSigning(decisions: recording).setDefaultFactory(markedFactory())
        ApproovService.setServiceMutator(signing)

        MiniSDKAttesterProxyController.setNextAttestationDirectiveJSON(
            #"{ "operation": "fetchSecureString", "response": { "status": "REJECTED" } }"#)
        XCTAssertNoThrow(try ApproovService.precheck())
        MiniSDKAttesterProxyController.setNextAttestationDirectiveJSON(
            #"{ "operation": "fetchApproovToken", "response": { "status": "REJECTED" } }"#)
        XCTAssertNoThrow(try ApproovService.fetchToken(url: targetURLString + "/direct"))
        XCTAssertFalse(signing.handlePinningShouldProcessRequest(hostname: targetHost))

        let processed = decide(targetURLString, mutator: signing)
        XCTAssertEqual(processed.decision, .ShouldProceed, String(describing: processed.error))
        XCTAssertEqual(processed.request.headers.first(name: "X-Mutator"), "recorded")
        XCTAssertTrue(processed.request.headers.first(name: "Signature-Input")?.contains("\"x-mutator\"") ?? false,
                      "the delegate's header is covered by the signature")

        let rejected = decide(targetURLString, tokenStatus: "REJECTED", mutator: signing)
        XCTAssertEqual(rejected.decision, .ShouldProceed, String(describing: rejected.error))
        XCTAssertEqual(signatureMemberNames(rejected.request), ["install"])

        let skipped = decide("https://skip.example.com", mutator: signing)
        XCTAssertEqual(skipped.decision, .ShouldIgnore)
        XCTAssertNil(skipped.request.headers.first(name: "Approov-Token"))

        let calls = recording.calls
        for expected in ["handlePrecheckResult:REJECTED",
                         "handleFetchTokenResult:REJECTED",
                         "handlePinningShouldProcessRequest",
                         "handleInterceptorShouldProcessRequest",
                         "handleInterceptorFetchTokenResult:SUCCESS",
                         "handleInterceptorFetchTokenResult:REJECTED",
                         "handleInterceptorProcessedRequest"] {
            XCTAssertTrue(calls.contains(expected), "\(expected) was not delegated: \(calls)")
        }
    }

    func testInitStillMakesTheCloseFailureDecisions() throws {
        XCTAssertEqual(String(describing: ApproovDefaultMessageSigning()), "ApproovDefaultMessageSigning")
        for status in ["NO_APPROOV_SERVICE", "NO_NETWORK", "REJECTED", "UNKNOWN_URL"] {
            let expected = decide(targetURLString, tokenStatus: status, mutator: ApproovCloseFailureMutator.CLOSE_FAILURE)
            let actual = decide(targetURLString, tokenStatus: status,
                                mutator: ApproovDefaultMessageSigning().setDefaultFactory(markedFactory()))
            XCTAssertEqual(actual.decision, expected.decision, status)
            XCTAssertEqual(String(reflecting: actual.error), String(reflecting: expected.error), status)
        }
        XCTAssertEqual(signatureMemberNames(decide(targetURLString, mutator: ApproovDefaultMessageSigning()
            .setDefaultFactory(markedFactory())).request), ["install"])
    }

    func testCombinedMakesTheGivenDecisionsAndSignsBoth() throws {
        let proceeded = decide(targetURLString, tokenStatus: "NO_NETWORK",
                               mutator: ApproovDefaultMessageSigning.combined(decisions: .ALWAYS_PROCEED))
        XCTAssertEqual(proceeded.decision, .ShouldProceed, String(describing: proceeded.error))
        XCTAssertEqual(signatureMemberNames(proceeded.request), ["install", "account"])

        XCTAssertEqual(decide(targetURLString, tokenStatus: "NO_NETWORK",
                              mutator: ApproovDefaultMessageSigning.combined(decisions: .CLOSE_FAILURE)).decision, .ShouldRetry)

        let recording = RecordingDecisions()
        XCTAssertEqual(decide(targetURLString, tokenStatus: "REJECTED",
                              mutator: ApproovDefaultMessageSigning.combined(decisions: recording)).decision, .ShouldProceed)
        XCTAssertTrue(recording.calls.contains("handleInterceptorFetchTokenResult:REJECTED"), "\(recording.calls)")
    }

    func testCombinedWithoutDecisionsMakesTheDefaultDecisions() throws {
        for status in ["NO_NETWORK", "REJECTED", "UNKNOWN_URL"] {
            let expected = decide(targetURLString, tokenStatus: status, mutator: ApproovCloseFailureMutator.DEFAULT)
            let actual = decide(targetURLString, tokenStatus: status, mutator: ApproovDefaultMessageSigning.combined())
            XCTAssertEqual(actual.decision, expected.decision, status)
            XCTAssertEqual(String(reflecting: actual.error), String(reflecting: expected.error), status)
        }
        XCTAssertEqual(signatureMemberNames(decide(targetURLString, mutator: ApproovDefaultMessageSigning.combined()).request),
                       ["install", "account"])
    }

    func testCombinedReturnsANewInstanceEachTime() {
        XCTAssertFalse(ApproovDefaultMessageSigning.combined() === ApproovDefaultMessageSigning.combined())
        XCTAssertFalse(ApproovDefaultMessageSigning.combined(decisions: .ALWAYS_PROCEED)
                       === ApproovDefaultMessageSigning.combined(decisions: .ALWAYS_PROCEED))
    }

    // MARK: - A signer, or a mutator that calls the signer, as the decisions

    func testASignerAsTheDecisionsGivesOnlyItsDecisions() throws {
        let recording = RecordingDecisions()
        var innerSignatures = 0
        let inner = ApproovDefaultMessageSigning(decisions: recording).setDefaultFactory(markedFactory())
            .setInstallMessageSignatureProviderForTesting { message in
                innerSignatures += 1
                return ApproovService.getInstallMessageSignature(message: message)
            }
        let outer = ApproovDefaultMessageSigning(decisions: inner).setDefaultFactory(markedFactory())
        XCTAssertEqual(String(describing: outer), String(describing: inner))
        let response = decide(targetURLString, mutator: outer)
        XCTAssertEqual(response.decision, .ShouldProceed, String(describing: response.error))
        XCTAssertEqual(recording.calls.filter { $0 == "handleInterceptorProcessedRequest" }.count, 1)
        XCTAssertEqual(innerSignatures, 0, "the signer passed as the decisions signed the request")
        XCTAssertEqual(response.request.headers.first(name: "X-Mutator"), "recorded")
        XCTAssertEqual(signatureMemberNames(response.request), ["install"])
    }

    /// A mutator that marks its request and has it signed by a signer making this mutator's decisions.
    private final class SelfSigning: ApproovServiceMutator {
        private(set) var calls = 0
        lazy var signer = ApproovDefaultMessageSigning(decisions: self).setDefaultFactory(
            ApproovDefaultMessageSigning.generateDefaultSignatureParametersFactory().addOptionalHeaders(["X-Mutator"]))

        func handleInterceptorProcessedRequest(_ request: ApproovRequest, changes: ApproovRequestMutations) throws -> ApproovRequest {
            calls += 1
            var marked = request
            marked.headers.replaceOrAdd(name: "X-Mutator", value: "marked")
            return try signer.handleInterceptorProcessedRequest(marked, changes: changes)
        }
    }

    func testADecisionsMutatorThatCallsTheSignerDoesNotLoop() throws {
        for installSigner in [false, true] {
            let selfSigning = SelfSigning()
            let label = installSigner ? "signer installed" : "mutator installed"
            let response = decide(targetURLString, mutator: installSigner ? selfSigning.signer : selfSigning)
            XCTAssertEqual(response.decision, .ShouldProceed, "\(label): \(String(describing: response.error))")
            XCTAssertEqual(selfSigning.calls, installSigner ? 1 : 2, label)
            XCTAssertEqual(response.request.headers.first(name: "X-Mutator"), "marked", label)
            XCTAssertEqual(signatureMemberNames(response.request), ["install"], label)
            let input = try XCTUnwrap(response.request.headers.first(name: "Signature-Input"), label)
            XCTAssertTrue(input.contains("\"x-mutator\""), "\(label): the mutator's header is not covered: \(input)")
        }
    }

    // MARK: - Missing signature logging

    @discardableResult
    private func sendCombined(installMissing: Bool, accountMissing: Bool) -> ApproovRequest {
        var signing = ApproovDefaultMessageSigning.combined()
        if installMissing { signing = signing.setInstallMessageSignatureProviderForTesting { _ in "not-base64" } }
        if accountMissing { signing = signing.setAccountMessageSignatureProviderForTesting { _ in "not-base64" } }
        let response = decide(targetURLString, mutator: signing)
        XCTAssertEqual(response.decision, .ShouldProceed, String(describing: response.error))
        return response.request
    }

    func testAMissingInstallSignatureWarnsOnceThenLogsAtDebug() {
        let lines = captureLogs(level: .debug) {
            let request = sendCombined(installMissing: true, accountMissing: false)
            XCTAssertEqual(request.headers.first(name: "Signature")?.hasPrefix("account="), true)
            sendCombined(installMissing: true, accountMissing: false)
        }
        XCTAssertEqual(levels(lines, containing: "install message signature unavailable, signed without it"), [.warning, .debug])
        XCTAssertTrue(levels(lines, containing: "account message signature").isEmpty)
    }

    func testAMissingAccountSignatureWarnsOnceThenLogsAtDebug() {
        let lines = captureLogs(level: .debug) {
            sendCombined(installMissing: false, accountMissing: true)
            sendCombined(installMissing: false, accountMissing: true)
        }
        XCTAssertEqual(levels(lines, containing: "account message signature unavailable, signed without it"), [.warning, .debug])
        XCTAssertTrue(levels(lines, containing: "install message signature").isEmpty)
    }

    func testBothMissingLogsAnErrorOnceThenDebugAndSendsUnsigned() {
        let lines = captureLogs(level: .debug) {
            let request = sendCombined(installMissing: true, accountMissing: true)
            XCTAssertNil(request.headers.first(name: "Signature"))
            sendCombined(installMissing: true, accountMissing: true)
        }
        let text = "no message signature could be produced, proceeding unsigned: install signature unavailable, account signature unavailable"
        XCTAssertEqual(levels(lines, containing: text), [.error, .debug])
        XCTAssertTrue(levels(lines, containing: "signed without it").isEmpty)
    }

    func testResetRestoresTheFirstTimeBehaviour() {
        let lines = captureLogs(level: .debug) {
            sendCombined(installMissing: true, accountMissing: false)
            sendCombined(installMissing: true, accountMissing: false)
            ApproovService.resetForTesting()
            try? ApproovService.initialize(config: accountID, comment: nil)
            sendCombined(installMissing: true, accountMissing: false)
        }
        XCTAssertEqual(levels(lines, containing: "install message signature unavailable, signed without it"), [.warning, .debug, .warning])
    }
}

/// A mutator that records each decision it is asked for, and marks the request it processed.
private final class RecordingDecisions: ApproovServiceMutator, CustomStringConvertible {
    private let lock = NSLock()
    private var log: [String] = []
    var calls: [String] { lock.lock(); defer { lock.unlock() }; return log }
    var description: String { return "Recording" }

    private func record(_ call: String) {
        lock.lock(); defer { lock.unlock() }
        log.append(call)
    }

    func handlePrecheckResult(_ approovResults: ApproovTokenFetchResult) throws {
        record("handlePrecheckResult:" + ApproovService.statusName(approovResults.status))
    }

    func handleFetchTokenResult(_ approovResults: ApproovTokenFetchResult) throws {
        record("handleFetchTokenResult:" + ApproovService.statusName(approovResults.status))
    }

    func handleFetchSecureStringResult(_ approovResults: ApproovTokenFetchResult, operation: String, key: String) throws {
        record("handleFetchSecureStringResult:\(operation):\(key):" + ApproovService.statusName(approovResults.status))
    }

    func handleFetchCustomJWTResult(_ approovResults: ApproovTokenFetchResult) throws {
        record("handleFetchCustomJWTResult:" + ApproovService.statusName(approovResults.status))
    }

    func handleInterceptorShouldProcessRequest(_ request: ApproovRequest) throws -> Bool {
        record("handleInterceptorShouldProcessRequest")
        return !request.hostname.contains("skip.example.com")
    }

    func handleInterceptorFetchTokenResult(_ approovResults: ApproovTokenFetchResult, url: String) throws -> Bool {
        record("handleInterceptorFetchTokenResult:" + ApproovService.statusName(approovResults.status))
        return true
    }

    func handleInterceptorHeaderSubstitutionResult(_ approovResults: ApproovTokenFetchResult, header: String) throws -> Bool {
        record("handleInterceptorHeaderSubstitutionResult:" + header)
        return false
    }

    func handleInterceptorProcessedRequest(_ request: ApproovRequest, changes: ApproovRequestMutations) throws -> ApproovRequest {
        record("handleInterceptorProcessedRequest")
        var recorded = request
        recorded.headers.replaceOrAdd(name: "X-Mutator", value: "recorded")
        return recorded
    }

    func handlePinningShouldProcessRequest(hostname: String) -> Bool {
        record("handlePinningShouldProcessRequest")
        return false
    }
}
