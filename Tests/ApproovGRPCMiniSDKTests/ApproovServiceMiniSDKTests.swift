import XCTest
import NIOHPACK
@testable import ApproovGRPC
import Approov
import MiniSDKTestSupport

/// Integration tests for the ApproovService gRPC service layer.
/// This is a testing requirement and has no production dependency.
final class ApproovServiceMiniSDKTests: XCTestCase {
    private let validInitialConfig = "#test-account#mAxOF0ekJUOC36J5XWmVmVipOcUoEdMjhPSp2FVtyTo="
    private let targetHost = "grpc.example.com"
    private let targetURLString = "https://grpc.example.com"

    override func setUpWithError() throws {
        try super.setUpWithError()
        MiniSDKAttesterProxyController.reset()
        ApproovService.resetForTesting()
        try initializeService(comment: nil)
    }

    override func tearDown() {
        MiniSDKAttesterProxyController.reset()
        ApproovService.resetForTesting()
        super.tearDown()
    }

    private func initializeService(comment: String?) throws {
        try ApproovService.initialize(config: validInitialConfig, comment: comment)
    }

    private func scenarioJSON(caseName: String, body: String) -> String {
        return "{\n  \"activeCase\": \"\(caseName)\",\n  \"cases\": {\n    \"\(caseName)\": {\n      \(body)\n    }\n  }\n}"
    }

    private func uniqueCaseName(prefix: String) -> String {
        return "\(prefix)-\(UUID().uuidString.lowercased())"
    }

    private func initializeService(scenarioJSON: String) throws {
        MiniSDKAttesterProxyController.reset()
        // a first initialization, so the SDK reads the pins of this scenario
        MiniSDKAttesterProxyController.resetSdkForTesting()
        MiniSDKAttesterProxyController.loadScenarioJSON(scenarioJSON)
        ApproovService.resetForTesting()
        try ApproovService.initialize(config: validInitialConfig, comment: nil)
    }

    private func decodeJWTBody(_ jwt: String) -> [String: Any]? {
        let parts = jwt.components(separatedBy: ".")
        guard parts.count == 3 else { return nil }
        var base64 = parts[1]
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 = base64.padding(toLength: base64.count + 4 - remainder, withPad: "=", startingAt: 0)
        }
        guard let data = Data(base64Encoded: base64) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any]
    }

    // MARK: - Initialization

    func testInitializeIgnoresSameConfigAndRejectsDifferentConfig() throws {
        // Same Config Re-initialization: forwarded to the SDK which returns false (already
        // initialized); the service layer treats this as success and remains fully initialized.
        XCTAssertNoThrow(try ApproovService.initialize(config: validInitialConfig, comment: nil))
        XCTAssertTrue(ApproovService.isInitialized())
        XCTAssertTrue(ApproovService.isApproovEnabled())

        // Different Non-empty Config Re-initialization: forwarded to the SDK which rejects it.
        // The native rejection is surfaced as an initializationFailure and the service-layer state
        // is left completely unchanged (still protected with the original config).
        let differentConfig = "#cb-other#mAxOF0ekJUOC36J5XWmVmVipOcUoEdMjhPSp2FVtyTo="
        XCTAssertThrowsError(try ApproovService.initialize(config: differentConfig, comment: nil)) { error in
            guard case ApproovError.initializationFailure = error else {
                return XCTFail("Expected initializationFailure, got \(error)")
            }
        }
        XCTAssertTrue(ApproovService.isInitialized())
        XCTAssertTrue(ApproovService.isApproovEnabled())
        XCTAssertEqual(ApproovService.approovConfigString, validInitialConfig)
    }

    func testInitializeWithEmptyConfigBypassesTokenInjection() throws {
        MiniSDKAttesterProxyController.reset()
        let domainsJSON = "\"protectedDomains\": [\"\(targetHost)\"]"
        MiniSDKAttesterProxyController.loadScenarioJSON(scenarioJSON(caseName: uniqueCaseName(prefix: "target-host"), body: domainsJSON))
        ApproovService.resetForTesting()
        try ApproovService.initialize(config: "", comment: nil)

        let headers: HPACKHeaders = [:]
        let updatedHeaders = try ApproovService.updateRequestHeaders(headers: headers, hostname: targetURLString, usesTLS: true)

        XCTAssertNil(updatedHeaders.first(name: "Approov-Token"))
    }

    func testInitializeWithEmptyConfigCanLaterEnableApproov() throws {
        MiniSDKAttesterProxyController.reset()
        let domainsJSON = "\"protectedDomains\": [\"\(targetHost)\"]"
        MiniSDKAttesterProxyController.loadScenarioJSON(scenarioJSON(caseName: uniqueCaseName(prefix: "target-host"), body: domainsJSON))
        ApproovService.resetForTesting()
        try ApproovService.initialize(config: "", comment: nil)

        // Assert the value, not the negation of an inequality: bypass mode must persist the
        // empty config string. Note approovConfigString is String?, so the previous
        // XCTAssertFalse(... != "") did fail on nil - it was unreadable, not permissive.
        XCTAssertEqual(ApproovService.approovConfigString, "")

        let plainHeaders: HPACKHeaders = [:]
        let plainUpdated = try ApproovService.updateRequestHeaders(headers: plainHeaders, hostname: targetURLString, usesTLS: true)
        XCTAssertNil(plainUpdated.first(name: "Approov-Token"))

        try ApproovService.initialize(config: validInitialConfig, comment: nil)

        let protectedHeaders: HPACKHeaders = [:]
        let protectedUpdated = try ApproovService.updateRequestHeaders(headers: protectedHeaders, hostname: targetURLString, usesTLS: true)
        XCTAssertNotNil(protectedUpdated.first(name: "Approov-Token"))
    }

    // MARK: - Request Processing & Token Behaviors

    func testPrecheckTreatsUnknownKeyAsSuccess() throws {
        XCTAssertNoThrow(try ApproovService.precheck())
    }

    func testGetDeviceIDReturnsMiniSDKDeviceID() {
        XCTAssertEqual(try? ApproovService.getDeviceID(), "daIvmEWBA2gvZny7a/RC/w==")
    }

    func testUpdateRequestAddsTokenAndSubstitutions() throws {
        try initializeService(
            scenarioJSON: scenarioJSON(
                caseName: uniqueCaseName(prefix: "substitutions"),
                body: """
                "protectedDomains": ["\(targetHost)"],
                "initialSecureStrings": {
                  "header-key": "header-secret"
                }
                """
            )
        )

        ApproovService.bindHeader = "authorization"
        ApproovService.addSubstitutionHeader(header: "api-key", prefix: nil)

        var headers: HPACKHeaders = [:]
        headers.add(name: "authorization", value: "Bearer oauth-token")
        headers.add(name: "api-key", value: "header-key")

        let updatedHeaders = try ApproovService.updateRequestHeaders(headers: headers, hostname: targetURLString, usesTLS: true)

        let token = updatedHeaders.first(name: "Approov-Token")
        XCTAssertNotNil(token)
        XCTAssertEqual(updatedHeaders.first(name: "api-key"), "header-secret")

        if let tokenStr = token, let payload = decodeJWTBody(tokenStr) {
            XCTAssertEqual(payload["did"] as? String, "daIvmEWBA2gvZny7a/RC/w==")
        }
    }

    func testNoApproovServiceProceedsWithAnEmptyTokenAndNoSubstitution() throws {
        // NO_APPROOV_SERVICE for an Approov API domain sends the request with an empty token header.
        // It is not a protected channel, so no secure string is fetched and the value stays as written.
        try initializeService(
            scenarioJSON: scenarioJSON(
                caseName: uniqueCaseName(prefix: "no-approov-service"),
                body: """
                "protectedDomains": ["\(targetHost)"],
                "pins": { "public-key-sha256": { "\(targetHost)": [] } },
                "fetchApproovToken": [
                  { "urlRegex": ".*", "status": "NO_APPROOV_SERVICE" }
                ],
                "initialSecureStrings": {
                  "header-key": "header-secret"
                }
                """
            )
        )

        ApproovService.addSubstitutionHeader(header: "api-key", prefix: nil)

        var headers: HPACKHeaders = [:]
        headers.add(name: "api-key", value: "header-key")

        let updated = try ApproovService.updateRequestHeaders(headers: headers, hostname: targetURLString, usesTLS: true)
        XCTAssertEqual(updated.first(name: "Approov-Token"), "", "the token header is present and empty")
        XCTAssertEqual(updated.first(name: "api-key"), "header-key", "no secure string without a protected channel")
    }

    func testFetchTokenReturnsSignedTokenWithExpectedClaims() throws {
        MiniSDKAttesterProxyController.reset()
        let domainsJSON = "\"protectedDomains\": [\"\(targetHost)\"]"
        MiniSDKAttesterProxyController.loadScenarioJSON(scenarioJSON(caseName: uniqueCaseName(prefix: "target-host"), body: domainsJSON))
        ApproovService.resetForTesting()
        try ApproovService.initialize(config: validInitialConfig, comment: nil)

        let token = try ApproovService.fetchToken(url: targetURLString)
        let payload = decodeJWTBody(token)

        XCTAssertNotNil(payload)
        XCTAssertEqual(payload?["did"] as? String, "daIvmEWBA2gvZny7a/RC/w==")
    }

    // MARK: - Message Signing

    /// Initializes with the target host marked as protected so token fetches succeed.
    private func initializeServiceWithTargetHost() throws {
        try initializeService(
            scenarioJSON: scenarioJSON(
                caseName: uniqueCaseName(prefix: "target-host"),
                body: "\"protectedDomains\": [\"\(targetHost)\"]"
            )
        )
    }

    func testInstallMessageSigningAddsSignatureHeaders() throws {
        try initializeServiceWithTargetHost()

        let factory = ApproovDefaultMessageSigning.generateDefaultSignatureParametersFactory()
            .setUseInstallMessageSigning()
        let signer = ApproovDefaultMessageSigning().setDefaultFactory(factory)
        ApproovService.setServiceMutator(signer)

        let updated = try ApproovService.updateRequestHeaders(
            headers: [:], hostname: targetURLString, path: "/echo.Echo/Get", usesTLS: true)

        XCTAssertNotNil(updated.first(name: "Approov-Token"))
        let signature = try XCTUnwrap(updated.first(name: "Signature"))
        let signatureInput = try XCTUnwrap(updated.first(name: "Signature-Input"))
        // Byte-sequence form per RFC 9421: install=:base64:
        XCTAssertTrue(signature.contains("install=:"), "Signature: \(signature)")
        XCTAssertTrue(signatureInput.contains("install=("), "Signature-Input: \(signatureInput)")
        XCTAssertFalse(signatureInput.contains("account="))
        // The signed components should include the derived components and the Approov token header.
        XCTAssertTrue(signatureInput.contains("\"@method\""))
        XCTAssertTrue(signatureInput.contains("\"@target-uri\""))
        XCTAssertTrue(signatureInput.lowercased().contains("\"approov-token\""))
    }

    func testAccountMessageSigningAddsSignatureHeaders() throws {
        try initializeServiceWithTargetHost()

        let factory = ApproovDefaultMessageSigning.generateDefaultSignatureParametersFactory()
            .setUseAccountMessageSigning()
        let signer = ApproovDefaultMessageSigning().setDefaultFactory(factory)
        ApproovService.setServiceMutator(signer)

        let updated = try ApproovService.updateRequestHeaders(
            headers: [:], hostname: targetURLString, path: "/echo.Echo/Get", usesTLS: true)

        XCTAssertNotNil(updated.first(name: "Approov-Token"))
        let signature = try XCTUnwrap(updated.first(name: "Signature"))
        XCTAssertTrue(signature.contains("account=:"), "Signature: \(signature)")
        XCTAssertTrue(try XCTUnwrap(updated.first(name: "Signature-Input")).contains("account=("))
    }

    func testSigningSkippedForUnprotectedRequest() throws {
        try initializeServiceWithTargetHost()

        let factory = ApproovDefaultMessageSigning.generateDefaultSignatureParametersFactory()
        let signer = ApproovDefaultMessageSigning().setDefaultFactory(factory)
        ApproovService.setServiceMutator(signer)

        // Positive control FIRST: the same signer on a PROTECTED host must actually sign. Without
        // this, the negative assertions below pass if signing is deleted, if the mutator is never
        // installed, or if updateRequestHeaders returns its input untouched - the test would prove
        // nothing about "skipped *because* unprotected".
        let protected = try ApproovService.updateRequestHeaders(
            headers: [:], hostname: targetURLString, path: "/echo.Echo/Get", usesTLS: true)
        XCTAssertNotNil(protected.first(name: "Approov-Token"),
                        "a protected host must still receive a token")
        let protectedSignature = protected.first(name: "Signature")
        XCTAssertNotNil(protectedSignature,
                        "the signer must sign a protected request, otherwise the negative case below is vacuous")
        XCTAssertNotNil(protected.first(name: "Signature-Input"))
        // RFC 8941 byte sequence: install=:<base64>:
        XCTAssertTrue(protectedSignature?.contains("=:") == true,
                      "expected a byte-sequence signature, got \(protectedSignature ?? "nil")")

        // A host that is not in the protected domains yields no Approov token, so there is nothing to
        // sign and no Signature header must be added.
        let updated = try ApproovService.updateRequestHeaders(
            headers: [:], hostname: "https://unprotected.example.com", path: "/echo.Echo/Get", usesTLS: true)

        XCTAssertNil(updated.first(name: "Approov-Token"))
        XCTAssertNil(updated.first(name: "Signature"))
        XCTAssertNil(updated.first(name: "Signature-Input"))
    }

    func testTargetUriIsNotDoublePrefixedWhenHostnameCarriesAScheme() throws {
        // The documented integration passes a bare host, but the exclusion matcher tolerates a
        // scheme-bearing one, so the signing components must too. Before this was fixed
        // getTargetUri() returned "https://https://grpc.example.com/echo.Echo/Get" for the shape
        // these very tests pass, producing a signature base no backend could reconstruct.
        let bare = ApproovGRPCComponentProvider(
            request: ApproovRequest(hostname: targetHost, headers: [:], path: "/echo.Echo/Get", usesTLS: true))
        let prefixed = ApproovGRPCComponentProvider(
            request: ApproovRequest(hostname: targetURLString, headers: [:], path: "/echo.Echo/Get", usesTLS: true))

        XCTAssertEqual(bare.getTargetUri(), "https://grpc.example.com/echo.Echo/Get")
        XCTAssertEqual(prefixed.getTargetUri(), bare.getTargetUri(),
                       "a scheme-bearing hostname must yield the same target URI as a bare one")
        XCTAssertEqual(prefixed.getAuthority(), targetHost,
                       "@authority must never carry a scheme")
    }

    func testUnsupportedSigningAlgorithmFailsClosed() throws {
        try initializeServiceWithTargetHost()

        final class UnsupportedAlgFactory: SignatureParametersFactory {
            override func buildSignatureParameters(provider: ApproovGRPCComponentProvider,
                                                   changes: ApproovRequestMutations) throws -> SignatureParameters {
                let params = try super.buildSignatureParameters(provider: provider, changes: changes)
                params.setAlg("unsupported-alg")
                return params
            }
        }

        let factory = UnsupportedAlgFactory().setUseInstallMessageSigning()
        let signer = ApproovDefaultMessageSigning().setDefaultFactory(factory)
        ApproovService.setServiceMutator(signer)

        // An unsupported algorithm is one of the two fail-closed cases: the request must be aborted.
        XCTAssertThrowsError(try ApproovService.updateRequestHeaders(
            headers: [:], hostname: targetURLString, path: "/echo.Echo/Get", usesTLS: true))
    }
}
