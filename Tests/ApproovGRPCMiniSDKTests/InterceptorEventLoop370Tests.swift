import XCTest
import GRPC
import NIOCore
import NIOPosix
import NIOHPACK
@testable import ApproovGRPC
import Approov
import MiniSDKTestSupport

/// The interceptor processes the call metadata off the event loop, which serves every call and connection of
/// its channels, and holds back the messages of the call until the metadata has gone. These tests make real
/// calls to a server in the test process, over a channel without TLS. The interceptor is told the channel uses
/// TLS, so it adds the token.
final class InterceptorEventLoop370Tests: XCTestCase {
    private let accountID = "#test-account#mAxOF0ekJUOC36J5XWmVmVipOcUoEdMjhPSp2FVtyTo="
    private let targetHost = "grpc.example.com"

    private var group: MultiThreadedEventLoopGroup!
    private var server: Server!
    private var connection: ClientConnection!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let caseName = "eventloop-\(UUID().uuidString.lowercased())"
        MiniSDKAttesterProxyController.reset()
        MiniSDKAttesterProxyController.resetSdkForTesting()
        MiniSDKAttesterProxyController.loadScenarioJSON("""
            { "activeCase": "\(caseName)", "cases": { "\(caseName)": {
                "protectedDomains": ["\(targetHost)"], "pins": { "public-key-sha256": { "\(targetHost)": [] } } } } }
            """)
        ApproovService.resetForTesting()
        ApproovService.setLoggingLevel(.off)
        try ApproovService.initialize(config: accountID, comment: nil)

        // one event loop, so a blocked loop would hold up the whole channel
        group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        server = try Server.insecure(group: group).withServiceProviders([EchoProvider()])
            .bind(host: "127.0.0.1", port: 0).wait()
        let port = try XCTUnwrap(server.channel.localAddress?.port)
        connection = ClientConnection.insecure(group: group).connect(host: "127.0.0.1", port: port)
    }

    override func tearDownWithError() throws {
        ApproovService.setServiceMutator(nil)
        MiniSDKAttesterProxyController.reset()
        ApproovService.resetForTesting()
        try connection?.close().wait()
        try server?.close().wait()
        try group?.syncShutdownGracefully()
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    /// Echoes the token header and the number of request messages in the trailers.
    private final class EchoProvider: CallHandlerProvider {
        var serviceName: Substring { "echo.Echo" }

        func handle(method name: Substring, context: CallHandlerContext) -> GRPCServerHandlerProtocol? {
            switch name {
            case "Get":
                return UnaryServerHandler(
                    context: context,
                    requestDeserializer: GRPCPayloadDeserializer<InterceptorTestPayload>(),
                    responseSerializer: GRPCPayloadSerializer<InterceptorTestPayload>(),
                    interceptors: []
                ) { _, callContext in
                    callContext.trailers.add(name: "echo-token", value: callContext.headers.first(name: "approov-token") ?? "")
                    return callContext.eventLoop.makeSucceededFuture(InterceptorTestPayload())
                }
            case "Collect":
                return ClientStreamingServerHandler(
                    context: context,
                    requestDeserializer: GRPCPayloadDeserializer<InterceptorTestPayload>(),
                    responseSerializer: GRPCPayloadSerializer<InterceptorTestPayload>(),
                    interceptors: []
                ) { callContext in
                    var count = 0
                    return callContext.eventLoop.makeSucceededFuture({ event in
                        switch event {
                        case .message:
                            count += 1
                        case .end:
                            callContext.trailers.add(name: "echo-token",
                                                     value: callContext.headers.first(name: "approov-token") ?? "")
                            callContext.trailers.add(name: "echo-count", value: "\(count)")
                            callContext.responsePromise.succeed(InterceptorTestPayload())
                        }
                    })
                }
            default:
                return nil
            }
        }
    }

    /// Holds up the Approov processing of a call until it is released.
    private final class HoldingMutator: ApproovServiceMutator {
        let entered = DispatchSemaphore(value: 0)
        let released = DispatchSemaphore(value: 0)

        func handleInterceptorShouldProcessRequest(_ request: ApproovRequest) throws -> Bool {
            entered.signal()
            released.wait()
            return true
        }
    }

    private func interceptor() -> ApproovClientInterceptor<InterceptorTestPayload, InterceptorTestPayload> {
        return ApproovClientInterceptor(hostname: targetHost, usesTLS: true)
    }

    /// True if the event loop runs a task within the timeout.
    private func loopIsFree(_ loop: EventLoop) -> Bool {
        let ran = expectation(description: "the event loop runs a task")
        loop.execute { ran.fulfill() }
        return XCTWaiter().wait(for: [ran], timeout: 2) == .completed
    }

    // MARK: - Tests

    func testTheEventLoopRunsWhileTheTokenIsFetched() throws {
        let holding = HoldingMutator()
        ApproovService.setServiceMutator(holding)
        let call: UnaryCall<InterceptorTestPayload, InterceptorTestPayload> = connection.makeUnaryCall(
            path: "/echo.Echo/Get", request: InterceptorTestPayload(), callOptions: CallOptions(),
            interceptors: [interceptor()])
        XCTAssertEqual(holding.entered.wait(timeout: .now() + 5), .success, "the processing did not start")
        let free = loopIsFree(call.eventLoop)
        holding.released.signal()
        XCTAssertTrue(free, "the event loop was blocked while the token was fetched")

        XCTAssertEqual(try call.status.wait().code, .ok)
        let token = try XCTUnwrap(call.trailingMetadata.wait().first(name: "echo-token"))
        XCTAssertFalse(token.isEmpty, "the server received no token")
    }

    func testMessagesSentWhileTheTokenIsFetchedFollowTheMetadata() throws {
        let holding = HoldingMutator()
        ApproovService.setServiceMutator(holding)
        let call: ClientStreamingCall<InterceptorTestPayload, InterceptorTestPayload> = connection.makeClientStreamingCall(
            path: "/echo.Echo/Collect", callOptions: CallOptions(), interceptors: [interceptor()])
        XCTAssertEqual(holding.entered.wait(timeout: .now() + 5), .success, "the processing did not start")
        let sent = call.sendMessages([InterceptorTestPayload(), InterceptorTestPayload(), InterceptorTestPayload()])
            .flatMap { call.sendEnd() }
        holding.released.signal()

        XCTAssertNoThrow(try sent.wait())
        XCTAssertEqual(try call.status.wait().code, .ok)
        let trailers = try call.trailingMetadata.wait()
        XCTAssertEqual(trailers.first(name: "echo-count"), "3")
        XCTAssertFalse(trailers.first(name: "echo-token")?.isEmpty ?? true, "the server received no token")
    }

    func testAFailedCallFailsTheMessagesThatWaited() throws {
        let holding = HoldingMutator()
        ApproovService.setServiceMutator(holding)
        MiniSDKAttesterProxyController.setNextAttestationDirectiveJSON(
            #"{ "operation": "fetchApproovToken", "response": { "status": "REJECTED" } }"#)
        let call: ClientStreamingCall<InterceptorTestPayload, InterceptorTestPayload> = connection.makeClientStreamingCall(
            path: "/echo.Echo/Collect", callOptions: CallOptions(), interceptors: [interceptor()])
        XCTAssertEqual(holding.entered.wait(timeout: .now() + 5), .success, "the processing did not start")
        let sent = call.sendMessage(InterceptorTestPayload())
        holding.released.signal()

        XCTAssertThrowsError(try sent.wait(), "a message of a failed call was sent")
        let status = try call.status.wait()
        XCTAssertEqual(status.code, .unavailable)
        XCTAssertTrue(status.message?.contains("REJECTED") ?? false, String(describing: status.message))
    }
}
