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
    // the test SDK gives a token only for a URL with a scheme
    private let targetURLString = "https://grpc.example.com"
    private let path = "/echo.Echo/Get"

    override func setUpWithError() throws {
        try super.setUpWithError()
        // the pins map lists the target host as an Approov API domain
        let caseName = "interceptor-\(UUID().uuidString.lowercased())"
        MiniSDKAttesterProxyController.reset()
        MiniSDKAttesterProxyController.resetSdkForTesting()
        MiniSDKAttesterProxyController.loadScenarioJSON("""
            { "activeCase": "\(caseName)", "cases": { "\(caseName)": {
                "protectedDomains": ["\(targetHost)"], "pins": { "public-key-sha256": { "\(targetHost)": [] } } } } }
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

    /// Makes a unary call through the interceptor and returns what reached the transport and the call status.
    private func call(_ interceptor: ApproovClientInterceptor<InterceptorTestPayload, InterceptorTestPayload>,
                      tokenStatus: String? = nil) throws -> CallResult {
        if let tokenStatus {
            MiniSDKAttesterProxyController.setNextAttestationDirectiveJSON(
                #"{ "operation": "fetchApproovToken", "response": { "status": "\#(tokenStatus)" } }"#)
        }
        let channel = FakeChannel()
        var sent: [FakeRequestPart<InterceptorTestPayload>] = []
        let response: FakeUnaryResponse<InterceptorTestPayload, InterceptorTestPayload> =
            channel.makeFakeUnaryResponse(path: path) { sent.append($0) }
        let rpc: UnaryCall<InterceptorTestPayload, InterceptorTestPayload> = channel.makeUnaryCall(
            path: path, request: InterceptorTestPayload(), callOptions: CallOptions(), interceptors: [interceptor])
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
        let result = try call(ApproovClientInterceptor(hostname: targetURLString), tokenStatus: "REJECTED")
        let status = try XCTUnwrap(result.status)
        XCTAssertEqual(status.code, .unavailable)
        XCTAssertTrue(status.message?.contains("REJECTED") ?? false, String(describing: status.message))
        guard case ApproovError.permanentError? = status.cause else {
            return XCTFail("the cause is the ApproovError, got \(String(describing: status.cause))")
        }
        XCTAssertTrue(result.sent.isEmpty, "no frame is sent: \(result.sent)")
    }

    func testCallThatProceedsCarriesTheToken() throws {
        let result = try call(ApproovClientInterceptor(hostname: targetURLString))
        XCTAssertEqual(result.status?.code, .ok)
        let token = try XCTUnwrap(result.metadata?.first(name: "Approov-Token"))
        XCTAssertFalse(token.isEmpty)
    }
}
