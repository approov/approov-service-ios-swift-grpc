import XCTest
import GRPC
import NIO
import NIOHPACK
@testable import ApproovGRPC
import Approov
import MiniSDKTestSupport

/// A request and reply payload for calls that only test the interceptor.
struct InterceptorTestPayload: GRPCPayload, Equatable {
    init() {}

    init(serializedByteBuffer: inout ByteBuffer) throws {}

    func serialize(into buffer: inout ByteBuffer) throws {}
}

/// Tests of ApproovClientInterceptor in a call pipeline: what the interceptor sends to the transport and
/// the status that the app receives. FakeChannel is deprecated in grpc-swift, but it is the only public
/// way to run interceptors without a server.
@available(swift, deprecated: 5.6)
final class Interceptor370Tests: XCTestCase {
    private let accountID = "#test-account#mAxOF0ekJUOC36J5XWmVmVipOcUoEdMjhPSp2FVtyTo="
    private let targetHost = "grpc.example.com"
    private let path = "/echo.Echo/Get"

    override func setUpWithError() throws {
        try super.setUpWithError()
        // the pins map lists the target host as an Approov API domain
        let caseName = "interceptor-\(UUID().uuidString.lowercased())"
        MiniSDKAttesterProxyController.reset()
        MiniSDKAttesterProxyController.resetSdkForTesting()
        MiniSDKAttesterProxyController.loadScenarioJSON("""
            { "activeCase": "\(caseName)", "cases": { "\(caseName)": {
                "protectedDomains": ["\(targetHost)"], "pins": { "public-key-sha256": { "\(targetHost)": [] } },
                "initialSecureStrings": { "header-key": "header-secret" } } } }
            """)
        ApproovService.resetForTesting()
        ApproovService.setLoggingLevel(.off)
        try ApproovService.initialize(config: accountID, comment: nil)
    }

    override func tearDown() {
        ApproovService.setServiceMutator(nil)
        MiniSDKAttesterProxyController.reset()
        ApproovService.resetForTesting()
        super.tearDown()
    }

    // MARK: - Helpers

    /// The parts that reached the transport and the status of the call.
    private struct CallResult {
        var sent: [FakeRequestPart<InterceptorTestPayload>]
        var status: GRPCStatus?

        /// The metadata that reached the transport, if any did.
        var metadata: HPACKHeaders? {
            for part in sent {
                if case .metadata(let headers) = part {
                    return headers
                }
            }
            return nil
        }
    }

    /// Records the URL that the package gives to the token fetch decision, then decides as the base mutator does.
    private final class RecordingMutator: ApproovServiceMutator {
        let base: ApproovServiceMutator
        var urls: [String] = []

        init(_ base: ApproovServiceMutator) {
            self.base = base
        }

        func handleInterceptorFetchTokenResult(_ approovResults: ApproovTokenFetchResult, url: String) throws -> Bool {
            urls.append(url)
            return try base.handleInterceptorFetchTokenResult(approovResults, url: url)
        }
    }

    /// Makes a unary call through the interceptor and returns what reached the transport and the call status.
    private func call(_ interceptor: ApproovClientInterceptor<InterceptorTestPayload, InterceptorTestPayload>,
                      headers: HPACKHeaders = [:], tokenStatus: String? = nil) throws -> CallResult {
        if let tokenStatus {
            MiniSDKAttesterProxyController.setNextAttestationDirectiveJSON(
                #"{ "operation": "fetchApproovToken", "response": { "status": "\#(tokenStatus)" } }"#)
        }
        let channel = FakeChannel()
        var sent: [FakeRequestPart<InterceptorTestPayload>] = []
        let response: FakeUnaryResponse<InterceptorTestPayload, InterceptorTestPayload> =
            channel.makeFakeUnaryResponse(path: path) { sent.append($0) }
        let rpc: UnaryCall<InterceptorTestPayload, InterceptorTestPayload> = channel.makeUnaryCall(
            path: path, request: InterceptorTestPayload(), callOptions: CallOptions(customMetadata: headers),
            interceptors: [interceptor])
        var status: GRPCStatus?
        rpc.status.whenSuccess { status = $0 }
        (rpc.eventLoop as? EmbeddedEventLoop)?.run()
        if status == nil {
            // the call went out, so the fake server ends it
            try response.sendMessage(InterceptorTestPayload())
            (rpc.eventLoop as? EmbeddedEventLoop)?.run()
        }
        return CallResult(sent: sent, status: status)
    }

    // MARK: - Abort

    func testAbortEndsTheCallWithUnavailableAndTheCauseAndSendsNothing() throws {
        let result = try call(ApproovClientInterceptor(hostname: targetHost, usesTLS: true), tokenStatus: "REJECTED")
        let status = try XCTUnwrap(result.status)
        XCTAssertEqual(status.code, .unavailable)
        XCTAssertTrue(status.message?.contains("REJECTED") ?? false, String(describing: status.message))
        guard case ApproovError.permanentError? = status.cause else {
            return XCTFail("the cause is the ApproovError, got \(String(describing: status.cause))")
        }
        XCTAssertTrue(result.sent.isEmpty, "no frame is sent: \(result.sent)")
    }

    func testCallThatProceedsCarriesTheToken() throws {
        let result = try call(ApproovClientInterceptor(hostname: targetHost, usesTLS: true))
        XCTAssertEqual(result.status?.code, .ok)
        let token = try XCTUnwrap(result.metadata?.first(name: "Approov-Token"))
        XCTAssertFalse(token.isEmpty)
    }

    // MARK: - Channel TLS

    func testTheSDKGetsAnHTTPSURLOnlyForAChannelWithTLS() throws {
        let recording = RecordingMutator(ApproovCloseFailureMutator.CLOSE_FAILURE)
        ApproovService.setServiceMutator(recording)
        _ = try call(ApproovClientInterceptor(hostname: targetHost, usesTLS: true))
        _ = try call(ApproovClientInterceptor(hostname: targetHost, usesTLS: false))
        XCTAssertEqual(recording.urls, ["https://\(targetHost)", "http://\(targetHost)"])
    }

    // The hostname-only initializer of 3.5.4 stays, deprecated. It acts as a channel with TLS on the default port.
    func testDeprecatedHostnameInitializerActsAsAChannelWithTLS() throws {
        let deprecated = ApproovClientInterceptor<InterceptorTestPayload, InterceptorTestPayload>(hostname: targetHost)
        XCTAssertTrue(deprecated.usesTLS)
        XCTAssertNil(deprecated.port)

        let recording = RecordingMutator(ApproovCloseFailureMutator.CLOSE_FAILURE)
        ApproovService.setServiceMutator(recording)
        _ = try call(deprecated)
        XCTAssertEqual(recording.urls, ["https://\(targetHost)"])

        var bases: [String] = []
        let factory = ApproovDefaultMessageSigning.generateDefaultSignatureParametersFactory().setUseAccountMessageSigning()
        let signing = ApproovDefaultMessageSigning().setDefaultFactory(factory)
            .setAccountMessageSignatureProviderForTesting { base in
                bases.append(base)
                return "AAAA"
            }
        ApproovService.setServiceMutator(signing)
        let result = try call(ApproovClientInterceptor(hostname: targetHost))
        XCTAssertEqual(result.status?.code, .ok)
        XCTAssertFalse(try XCTUnwrap(result.metadata?.first(name: "Approov-Token")).isEmpty)
        XCTAssertNotNil(result.metadata?.first(name: "Signature"))
        XCTAssertTrue(bases.first?.contains("\"@target-uri\": https://\(targetHost)\(path)\n") ?? false, "\(bases)")
    }

    func testChannelWithoutTLSFailsWithBadURLUnderCloseFailure() throws {
        let mutators: [(String, ApproovServiceMutator)] = [("CLOSE_FAILURE", ApproovCloseFailureMutator.CLOSE_FAILURE),
                                                           ("DEFAULT", ApproovCloseFailureMutator.DEFAULT)]
        for (name, mutator) in mutators {
            ApproovService.setServiceMutator(mutator)
            let result = try call(ApproovClientInterceptor(hostname: targetHost, usesTLS: false),
                                  headers: ["Api-Key": "header-key"])
            XCTAssertEqual(result.status?.code, .unavailable, name)
            XCTAssertTrue(result.status?.message?.contains("BAD_URL") ?? false, "\(name): \(String(describing: result.status))")
            guard case ApproovError.permanentError? = result.status?.cause else {
                XCTFail("\(name): the cause is the ApproovError, got \(String(describing: result.status?.cause))")
                continue
            }
            XCTAssertTrue(result.sent.isEmpty, "\(name): no frame is sent: \(result.sent)")
        }
    }

    func testChannelWithoutTLSProceedsWithNoApproovChangeUnderAlwaysProceed() throws {
        ApproovService.addSubstitutionHeader(header: "Api-Key", prefix: nil)
        ApproovService.setUseApproovStatusIfNoToken(shouldUse: true)
        let signing = ApproovDefaultMessageSigning.combined(decisions: .ALWAYS_PROCEED)
        let mutators: [(String, ApproovServiceMutator)] = [("ALWAYS_PROCEED", ApproovAlwaysProceedMutator.ALWAYS_PROCEED),
                                                           ("combined(decisions: .ALWAYS_PROCEED)", signing)]
        for (name, mutator) in mutators {
            ApproovService.setServiceMutator(mutator)
            let result = try call(ApproovClientInterceptor(hostname: targetHost, usesTLS: false),
                                  headers: ["Api-Key": "header-key"])
            XCTAssertEqual(result.status?.code, .ok, name)
            let metadata = try XCTUnwrap(result.metadata, name)
            XCTAssertNil(metadata.first(name: "Approov-Token"), "\(name): no token header")
            XCTAssertNil(metadata.first(name: "Approov-TraceID"), "\(name): no trace header")
            XCTAssertNil(metadata.first(name: "Signature"), "\(name): no signature")
            XCTAssertNil(metadata.first(name: "Signature-Input"), "\(name): no signature input")
            XCTAssertEqual(metadata.first(name: "Api-Key"), "header-key", "\(name): no secure string")
        }
    }

    func testHelperWithoutTLSReturnsTheHeadersUnchangedUnderAlwaysProceed() throws {
        ApproovService.addSubstitutionHeader(header: "Api-Key", prefix: nil)
        ApproovService.setServiceMutator(ApproovAlwaysProceedMutator.ALWAYS_PROCEED)
        let headers: HPACKHeaders = ["Api-Key": "header-key"]
        let updated = try ApproovService.updateRequestHeaders(headers: headers, hostname: targetHost, path: path,
                                                              usesTLS: false)
        XCTAssertEqual(updated, headers, "no token, trace header or secure string on a channel without TLS")
    }

    func testTLSBuilderMakesAnInterceptorForItsChannel() throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let builder = ApproovClientConnection.usingTLSBackedByNIOSSL(on: group)
        let connection = builder.connect(host: targetHost, port: 443)
        defer { try? connection.close().wait() }
        let interceptor: ApproovClientInterceptor<InterceptorTestPayload, InterceptorTestPayload> = builder.makeInterceptor()
        XCTAssertEqual(interceptor.hostname, targetHost)
        XCTAssertTrue(interceptor.usesTLS)
    }

    // MARK: - Port

    func testTheSDKURLCarriesAPortThatIsNotTheDefault() throws {
        let recording = RecordingMutator(ApproovAlwaysProceedMutator.ALWAYS_PROCEED)
        ApproovService.setServiceMutator(recording)
        _ = try call(ApproovClientInterceptor(hostname: targetHost, port: 8443, usesTLS: true))
        _ = try call(ApproovClientInterceptor(hostname: targetHost, port: 443, usesTLS: true))
        _ = try call(ApproovClientInterceptor(hostname: targetHost, port: 8080, usesTLS: false))
        _ = try call(ApproovClientInterceptor(hostname: targetHost, port: 80, usesTLS: false))
        XCTAssertEqual(recording.urls, ["https://\(targetHost):8443", "https://\(targetHost)",
                                        "http://\(targetHost):8080", "http://\(targetHost)"])
    }

    func testSignedTargetURILeavesOutThePortAsGRPCSwiftDoes() throws {
        var bases: [String] = []
        let factory = ApproovDefaultMessageSigning.generateDefaultSignatureParametersFactory().setUseAccountMessageSigning()
        let signing = ApproovDefaultMessageSigning().setDefaultFactory(factory)
            .setAccountMessageSignatureProviderForTesting { base in
                bases.append(base)
                return "AAAA"
            }
        ApproovService.setServiceMutator(signing)
        let result = try call(ApproovClientInterceptor(hostname: targetHost, port: 8443, usesTLS: true))
        XCTAssertNotNil(result.metadata?.first(name: "Signature"))
        _ = try call(ApproovClientInterceptor(hostname: targetHost, port: 443, usesTLS: true))
        XCTAssertEqual(bases.count, 2, "\(bases)")
        // grpc-swift sends ":authority" without the port, so the signed values have none either
        XCTAssertTrue(bases.first?.contains("\"@target-uri\": https://\(targetHost)\(path)\n") ?? false, "8443 is left out: \(bases)")
        XCTAssertTrue(bases.last?.contains("\"@target-uri\": https://\(targetHost)\(path)\n") ?? false, "443 is left out: \(bases)")
    }

    func testTLSBuilderInterceptorTakesThePortOfTheChannel() throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let builder = ApproovClientConnection.usingTLSBackedByNIOSSL(on: group)
        let connection = builder.connect(host: targetHost, port: 8443)
        defer { try? connection.close().wait() }
        let interceptor: ApproovClientInterceptor<InterceptorTestPayload, InterceptorTestPayload> = builder.makeInterceptor()
        XCTAssertEqual(interceptor.port, 8443)
    }
}
