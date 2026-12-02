import XCTest
import NIO
import NIOSSL
@testable import ApproovGRPC
import Approov
import MiniSDKTestSupport

/// Tests of TLS pin checking: host lookup, the validated certificate path, Managed Trust Roots, OS trust
/// fallback, missing pins, IP addresses, handshake completion and logging.
final class Pinning370Tests: XCTestCase {
    private let accountID = "#test-account#mAxOF0ekJUOC36J5XWmVmVipOcUoEdMjhPSp2FVtyTo="
    private let host = "www.apple.com"
    private let wrongPin = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="

    // Trust evaluation date for the recorded certificates (2026-11-19T00:00:00Z).
    private let fixtureDate = Date(timeIntervalSince1970: 1_795_046_400)

    override func setUpWithError() throws {
        try super.setUpWithError()
        try initializeService()
    }

    override func tearDown() {
        ApproovService.logSink = nil
        MiniSDKAttesterProxyController.setPinsUnavailable(false)
        MiniSDKAttesterProxyController.reset()
        ApproovService.resetForTesting()
        super.tearDown()
    }

    // MARK: - Helpers

    /// Initializes the service with the scenario fields, for example a pins map.
    private func initializeService(scenarioBody: String = "") throws {
        let caseName = "pinning-\(UUID().uuidString.lowercased())"
        MiniSDKAttesterProxyController.reset()
        // a first initialization, so the SDK reads the pins of this scenario
        MiniSDKAttesterProxyController.resetSdkForTesting()
        MiniSDKAttesterProxyController.loadScenarioJSON("""
            { "activeCase": "\(caseName)", "cases": { "\(caseName)": { \(scenarioBody) } } }
            """)
        ApproovService.resetForTesting()
        ApproovService.setLoggingLevel(.off)
        try ApproovService.initialize(config: accountID, comment: nil)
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

    private func certificate(_ base64: String) throws -> SecCertificate {
        let data = try XCTUnwrap(Data(base64Encoded: base64))
        return try XCTUnwrap(SecCertificateCreateWithData(nil, data as CFData))
    }

    private func nioCertificate(_ base64: String) throws -> NIOSSLCertificate {
        let data = try XCTUnwrap(Data(base64Encoded: base64))
        return try NIOSSLCertificate(bytes: [UInt8](data), format: .der)
    }

    private func spkiPin(_ certificate: SecCertificate) throws -> String {
        let spki = try XCTUnwrap(ApproovPinningVerifier.publicKeyInfoOfCertificate(certificate: certificate))
        return ApproovPinningVerifier.sha256(data: spki).base64EncodedString()
    }

    /// The peer chain that the server sends: the leaf and the intermediate, without the root.
    private func peerChain() throws -> [NIOSSLCertificate] {
        [try nioCertificate(TestCertificates.appleLeaf), try nioCertificate(TestCertificates.appleEVCA)]
    }

    private func verifier(hostname: String? = nil) -> ApproovPinningVerifier {
        let validator = SecurityFrameworkValidator(trustRoots: .default, additionalTrustRoots: [], hostname: hostname ?? host)
        validator.verifyDate = fixtureDate
        return ApproovPinningVerifier(securityFrameworkValidator: validator)
    }

    /// The certificate path that trust evaluation built for the peer chain, through the layer's validator.
    private func validatedPath() throws -> [SecCertificate] {
        let trust = try XCTUnwrap(try verifier().securityFrameworkValidator.validateSecurityFramework(certChain: try peerChain()),
                                  "control: the recorded chain must validate")
        return try XCTUnwrap(ApproovPinningVerifier.evaluatedCertificateChain(from: trust))
    }

    private struct Fixture {
        let leaf: SecCertificate
        let ca: SecCertificate
        let path: [SecCertificate]
        let caPin: String
        let rootPin: String
    }

    private func fixture() throws -> Fixture {
        let path = try validatedPath()
        XCTAssertEqual(path.count, 3, "control: trust evaluation adds the root that the server did not send")
        return Fixture(leaf: try certificate(TestCertificates.appleLeaf), ca: try certificate(TestCertificates.appleEVCA),
                       path: path, caPin: try spkiPin(path[1]), rootPin: try spkiPin(try XCTUnwrap(path.last)))
    }

    private func assertPinningError(_ body: @autoclosure () throws -> Any, _ message: String,
                                    file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try body(), message, file: file, line: line) { error in
            guard case ApproovError.pinningError = error else {
                return XCTFail("\(message): expected ApproovError.pinningError, got \(error)", file: file, line: line)
            }
        }
    }

    // MARK: - Host lookup

    func testPinLookupIgnoresCaseAndTrailingDot() throws {
        let f = try fixture()
        XCTAssertTrue(try ApproovPinningVerifier.hasApproovPinMatch(host: host, certChain: f.path,
                                                                    pins: ["WWW.Apple.COM.": [f.caPin]]),
                      "a key that differs in case and a trailing dot finds the host")
        XCTAssertTrue(try ApproovPinningVerifier.hasApproovPinMatch(host: "WWW.APPLE.COM.", certChain: f.path,
                                                                    pins: [host: [f.caPin]]),
                      "a host that differs in case and a trailing dot finds the key")
        XCTAssertFalse(try ApproovPinningVerifier.hasApproovPinMatch(host: "WWW.APPLE.COM.", certChain: f.path,
                                                                     pins: [host: [wrongPin]]),
                       "the normalised host is checked against its own pins")
    }

    func testUnknownHostIsAllowed() throws {
        let f = try fixture()
        XCTAssertTrue(try ApproovPinningVerifier.hasApproovPinMatch(host: host, certChain: f.path,
                                                                    pins: ["other.example.com": [wrongPin], "*": [wrongPin]]),
                      "a host that is not a key of the pins map is not pinned, and \"*\" is never a pattern")
        XCTAssertTrue(try ApproovPinningVerifier.hasApproovPinMatch(host: host, certChain: f.path, pins: [:]))
    }

    func testIPAddressIsCheckedOnlyWhenItHasKeys() throws {
        let f = try fixture()
        XCTAssertTrue(try ApproovPinningVerifier.hasApproovPinMatch(host: "192.0.2.1", certChain: f.path,
                                                                    pins: [host: [wrongPin]]),
                      "an IP address with no keys is not pinned")
        XCTAssertFalse(try ApproovPinningVerifier.hasApproovPinMatch(host: "192.0.2.1", certChain: f.path,
                                                                     pins: ["192.0.2.1": [wrongPin]]),
                       "an IP address with keys is checked")
        XCTAssertTrue(try ApproovPinningVerifier.hasApproovPinMatch(host: "[2001:DB8::1]", certChain: f.path,
                                                                    pins: ["2001:db8:0:0::1": [f.caPin]]),
                      "IPv6 addresses are compared in canonical form")
        XCTAssertEqual(ApproovPinningVerifier.pinLookupKey("[2001:DB8:0::1]"), ApproovPinningVerifier.pinLookupKey("2001:db8::1"))
        XCTAssertEqual(ApproovPinningVerifier.pinLookupKey("192.0.2.1"), "192.0.2.1")
    }

    // MARK: - Validated certificate path

    func testManagedTrustRootPinMatchesWhenServerOmitsRoot() throws {
        let f = try fixture()
        let pins = [host: [String](), "*": [f.rootPin]]
        XCTAssertFalse(try ApproovPinningVerifier.hasApproovPinMatch(host: host, certChain: [f.leaf, f.ca], pins: pins),
                       "control: the chain that the server sends does not contain the root")
        XCTAssertTrue(try ApproovPinningVerifier.hasApproovPinMatch(host: host, certChain: f.path, pins: pins),
                      "a Managed Trust Roots key matches the root that trust evaluation added")

        // The same check through the handshake verification, with the pins from the SDK
        try initializeService(scenarioBody: """
            "pins": { "public-key-sha256": { "\(host)": [], "*": ["\(f.rootPin)"] } }
            """)
        XCTAssertEqual(try verifier().evaluateConnection(certChain: try peerChain()), .certificateVerified)
    }

    func testHostPinRejectsChainWithoutItsKey() throws {
        try initializeService(scenarioBody: """
            "pins": { "public-key-sha256": { "\(host)": ["\(wrongPin)"] } }
            """)
        let lines = try captureLogs(level: .error) {
            XCTAssertEqual(try verifier().evaluateConnection(certChain: try peerChain()), .failed)
        }
        XCTAssertTrue(lines.contains { $0.0 == .error && $0.1.contains("Pinning rejection for \(host)") }, "\(lines)")
    }

    // MARK: - OS trust fallback

    func testHostWithNoPinsAndNoManagedTrustRootsWarnsOnce() throws {
        let f = try fixture()
        // A host that no other test uses, so that no earlier warning for the same pin set applies
        let unpinnedHost = "no-pins-\(UUID().uuidString.lowercased()).example.com"
        for pins in [[unpinnedHost: [String]()], [unpinnedHost: [String](), "*": [String]()]] {
            let lines = try captureLogs(level: .debug) {
                for _ in 0..<3 {
                    XCTAssertTrue(try ApproovPinningVerifier.hasApproovPinMatch(host: unpinnedHost, certChain: f.path, pins: pins))
                }
            }
            let warnings = lines.filter { $0.0 == .warning && $0.1.contains(unpinnedHost) }
            XCTAssertEqual(warnings.count, 1, "one warning per host: \(lines)")
            XCTAssertFalse(lines.contains { $0.1.contains(f.caPin) || $0.1.contains(f.rootPin) }, "never a pin")
        }
    }

    // MARK: - Missing pins

    func testMissingPinsRefuseTheConnection() throws {
        let f = try fixture()
        assertPinningError(try ApproovPinningVerifier.hasApproovPinMatch(host: host, certChain: f.path, pins: nil),
                           "nil pins refuse a listed host")
        assertPinningError(try ApproovPinningVerifier.hasApproovPinMatch(host: "unknown.example.com", certChain: f.path, pins: nil),
                           "nil pins refuse a host that would otherwise be unpinned")

        try initializeService(scenarioBody: """
            "pins": { "public-key-sha256": { "\(host)": ["\(f.caPin)"] } }
            """)
        XCTAssertEqual(try verifier().evaluateConnection(certChain: try peerChain()), .certificateVerified,
                       "control: with pins available the connection is accepted")
        MiniSDKAttesterProxyController.setPinsUnavailable(true)
        assertPinningError(try ApproovPinningVerifier.hasApproovPinMatch(host: host, certChain: f.path),
                           "the SDK returns no pins")
        assertPinningError(try verifier().evaluateConnection(certChain: try peerChain()),
                           "the handshake verification refuses the connection")
    }

    // MARK: - Handshake completion

    private func verifyHandshake(_ verifier: ApproovPinningVerifier) throws -> Result<NIOSSLVerificationResult, Error> {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let promise = group.next().makePromise(of: NIOSSLVerificationResult.self)
        let completed = expectation(description: "the verification completes the promise")
        let lock = NSLock()
        var outcome: Result<NIOSSLVerificationResult, Error>?
        promise.futureResult.whenComplete { result in
            lock.lock()
            outcome = result
            lock.unlock()
            completed.fulfill()
        }
        verifier.verifyPinning(certChain: try peerChain(), promise: promise)
        wait(for: [completed], timeout: 30)
        lock.lock()
        defer { lock.unlock() }
        return try XCTUnwrap(outcome)
    }

    func testFailedTrustEvaluationCompletesThePromiseWithAFailure() throws {
        // The certificate is not valid for this host, so trust evaluation returns false without an error
        let outcome = try verifyHandshake(verifier(hostname: "mismatch.example.com"))
        guard case .failure(ApproovError.pinningError) = outcome else {
            return XCTFail("expected a pinning error, got \(outcome)")
        }
    }

    func testAcceptedHandshakeCompletesThePromise() throws {
        let f = try fixture()
        try initializeService(scenarioBody: """
            "pins": { "public-key-sha256": { "\(host)": ["\(f.caPin)"] } }
            """)
        guard case .success(.certificateVerified) = try verifyHandshake(verifier()) else {
            return XCTFail("expected the handshake to be verified")
        }
    }

    func testNotInitializedUsesOSTrustAndLogsAnError() throws {
        ApproovService.resetForTesting()
        let lines = try captureLogs(level: .error) {
            XCTAssertEqual(try verifier().evaluateConnection(certChain: try peerChain()), .certificateVerified)
        }
        XCTAssertTrue(lines.contains { $0.0 == .error && $0.1.contains("not initialized") && $0.1.contains(host) }, "\(lines)")
    }

    // MARK: - Logging

    func testMatchedPinLineCarriesNoPin() throws {
        let f = try fixture()
        let lines = try captureLogs(level: .debug) {
            XCTAssertTrue(try ApproovPinningVerifier.hasApproovPinMatch(host: host, certChain: f.path,
                                                                        pins: [host: [], "*": [f.rootPin]]))
            XCTAssertFalse(try ApproovPinningVerifier.hasApproovPinMatch(host: host, certChain: f.path,
                                                                         pins: [host: [wrongPin]]))
        }
        XCTAssertTrue(lines.contains { $0.0 == .debug && $0.1.contains("Matched pin for \(host)") },
                      "control: the match line reaches the log at debug: \(lines)")
        XCTAssertTrue(lines.contains { $0.0 == .error && $0.1.contains("Pinning rejection for \(host)") },
                      "control: the rejection line reaches the log at error: \(lines)")
        XCTAssertFalse(lines.contains { $0.1.contains(f.rootPin) || $0.1.contains(wrongPin) }, "no line carries a pin")
    }

    func testLoggingOffSilencesPinning() throws {
        let f = try fixture()
        let unpinnedHost = "silent-\(UUID().uuidString.lowercased()).example.com"
        let lines = try captureLogs(level: .off) {
            XCTAssertTrue(try ApproovPinningVerifier.hasApproovPinMatch(host: host, certChain: f.path, pins: [host: [f.caPin]]))
            XCTAssertFalse(try ApproovPinningVerifier.hasApproovPinMatch(host: host, certChain: f.path, pins: [host: [wrongPin]]))
            XCTAssertTrue(try ApproovPinningVerifier.hasApproovPinMatch(host: unpinnedHost, certChain: f.path, pins: [unpinnedHost: []]))
            XCTAssertTrue(try ApproovPinningVerifier.hasApproovPinMatch(host: "unknown.example.com", certChain: f.path, pins: [:]))
            ApproovService.resetForTesting()
            XCTAssertEqual(try verifier().evaluateConnection(certChain: try peerChain()), .certificateVerified)
        }
        XCTAssertTrue(lines.isEmpty, "OFF writes no pinning line: \(lines)")
    }
}

/// Recorded public certificates of www.apple.com (DER, base64). The server sends the leaf and the
/// intermediate. Trust evaluation adds the root from the system trust store.
private enum TestCertificates {
    static let appleLeaf = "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"
    static let appleEVCA = "MIIFHjCCBAagAwIBAgIQBPIuzCH8tDgqwouPLWQfwDANBgkqhkiG9w0BAQsFADBhMQswCQYDVQQGEwJVUzEVMBMGA1UEChMMRGlnaUNlcnQgSW5jMRkwFwYDVQQLExB3d3cuZGlnaWNlcnQuY29tMSAwHgYDVQQDExdEaWdpQ2VydCBHbG9iYWwgUm9vdCBHMjAeFw0yMDA0MjkxMjU1MzRaFw0zMDA0MTAyMzU5NTlaMFExCzAJBgNVBAYTAlVTMRMwEQYDVQQKEwpBcHBsZSBJbmMuMS0wKwYDVQQDEyRBcHBsZSBQdWJsaWMgRVYgU2VydmVyIFJTQSBDQSAxIC0gRzEwggEiMA0GCSqGSIb3DQEBAQUAA4IBDwAwggEKAoIBAQDfn5fdV0A4cCNFu0EvUgduZVPyPZity4q8Re1TcE9qGyWoVpzHm9OluDlqwcvudbLwBe25PWA2Z9xFpVKK9jGW6Vt79N7if7dfi9w2+2zG+/wJu1Z6TA8RENTVuJTaMwqQXw1dTkZEOgjCEKa75uyzXl+mIa0s4GdxkCBclGI9WDsUFlLj3A6eBIzeTomTl7LhIV+nQUEWTqkwG5Pcxckiv7Xn1mu7EVWUukZWY8uL+KhcTJQZYtxNj3PeM73WZ3fraixPA+RBkVnG5NgObRnrk5VHwjntbit9892kp7EISZK4Izfm99QgP4V2IqHFsKxfCnZqfwUHikxftIVkjXIdAgMBAAGjggHgMIIB3DAdBgNVHQ4EFgQU073BPKDPNbk0xdTb2hAOTN5q/lgwHwYDVR0jBBgwFoAUTiJUIBiV5uNu5g/6+rkS7QYXjzkwDgYDVR0PAQH/BAQDAgGGMB0GA1UdJQQWMBQGCCsGAQUFBwMBBggrBgEFBQcDAjASBgNVHRMBAf8ECDAGAQH/AgEAMDQGCCsGAQUFBwEBBCgwJjAkBggrBgEFBQcwAYYYaHR0cDovL29jc3AuZGlnaWNlcnQuY29tMEIGA1UdHwQ7MDkwN6A1oDOGMWh0dHA6Ly9jcmwzLmRpZ2ljZXJ0LmNvbS9EaWdpQ2VydEdsb2JhbFJvb3RHMi5jcmwwgdwGA1UdIASB1DCB0TCBxQYJYIZIAYb9bAIBMIG3MCgGCCsGAQUFBwIBFhxodHRwczovL3d3dy5kaWdpY2VydC5jb20vQ1BTMIGKBggrBgEFBQcCAjB+DHxBbnkgdXNlIG9mIHRoaXMgQ2VydGlmaWNhdGUgY29uc3RpdHV0ZXMgYWNjZXB0YW5jZSBvZiB0aGUgUmVseWluZyBQYXJ0eSBBZ3JlZW1lbnQgbG9jYXRlZCBhdCBodHRwczovL3d3dy5kaWdpY2VydC5jb20vcnBhLXVhMAcGBWeBDAEBMA0GCSqGSIb3DQEBCwUAA4IBAQBD9c6SmtMxGjRwc/A1bPiM+r1qj5xbDzGn6s6m6oggm9UeBLCSUNJthKffNPqqwtULeeUddssewaOZX+uHjG9bY/O9J1VQtGtXI2hndyAPiloqNjf5iBW16h3ZIUFQL319hISioItFVJZnVe4gjNEWio1ZRwO5A4e/H69/lPAX294yGtYGllAdv2NexhUMfjODhCajoTJmkXbyIpYzTNkgDXvQptTecrvr0rPzEMWfTtGSppbOC+s/5jG3aJ6GJn49Ram1ZLEGHTx9PWUoHth9Lj7vwFBD9667x9m9nUhuET9a3XvNep+N7w96ZqH2fAqUBW1kl6u3u67D6mvDsCQr"
}
