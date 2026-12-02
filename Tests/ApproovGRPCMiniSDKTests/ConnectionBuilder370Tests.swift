import XCTest
import GRPC
import NIOCore
import NIOPosix
@testable import ApproovGRPC

/// Options of the ApproovClientConnection builder that it passes on to grpc-swift.
final class ConnectionBuilder370Tests: XCTestCase {

    /// Records whether each state change was delivered on the expected queue.
    private final class QueueCheckingDelegate: ConnectivityStateDelegate {
        let key: DispatchSpecificKey<String>
        let changed: XCTestExpectation
        private let lock = NSLock()
        private var onQueue: [Bool] = []

        init(key: DispatchSpecificKey<String>, changed: XCTestExpectation) {
            self.key = key
            self.changed = changed
        }

        var deliveredOnQueue: [Bool] {
            lock.lock()
            defer { lock.unlock() }
            return onQueue
        }

        func connectivityStateDidChange(from oldState: ConnectivityState, to newState: ConnectivityState) {
            lock.lock()
            onQueue.append(DispatchQueue.getSpecific(key: key) == "delegate-queue")
            lock.unlock()
            changed.fulfill()
        }
    }

    func testTheConnectivityDelegateRunsOnTheGivenQueue() throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let key = DispatchSpecificKey<String>()
        let queue = DispatchQueue(label: "io.approov.test.connectivity")
        queue.setSpecific(key: key, value: "delegate-queue")
        let changed = expectation(description: "a connectivity state change")
        changed.assertForOverFulfill = false
        let delegate = QueueCheckingDelegate(key: key, changed: changed)

        // nothing listens on port 1, so the connection only tries to connect
        let connection = ApproovClientConnection.usingTLSBackedByNIOSSL(on: group)
            .withConnectivityStateDelegate(delegate, executingOn: queue)
            .withConnectionBackoff(retries: .none)
            .withCallStartBehavior(.fastFailure)
            .connect(host: "127.0.0.1", port: 1)
        defer { try? connection.close().wait() }
        let call: UnaryCall<InterceptorTestPayload, InterceptorTestPayload> = connection.makeUnaryCall(
            path: "/echo.Echo/Get", request: InterceptorTestPayload(), callOptions: CallOptions())
        _ = try? call.status.wait()

        wait(for: [changed], timeout: 5)
        XCTAssertFalse(delegate.deliveredOnQueue.isEmpty)
        XCTAssertTrue(delegate.deliveredOnQueue.allSatisfy { $0 }, "a state change was not delivered on the given queue")
    }

    // MARK: - Server hostname override

    func testTheOverrideIsTheHostOfTheInterceptor() throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let builder = ApproovClientConnection.usingTLSBackedByNIOSSL(on: group)
            .withTLS(serverHostnameOverride: "grpc.example.com")
        let connection = builder.connect(host: "192.0.2.1", port: 8443)
        defer { try? connection.close().wait() }
        let interceptor: ApproovClientInterceptor<InterceptorTestPayload, InterceptorTestPayload> = builder.makeInterceptor()
        XCTAssertEqual(interceptor.hostname, "grpc.example.com", "grpc-swift sends the override as :authority")
        XCTAssertEqual(interceptor.port, 8443)
    }

    func testWithoutAnOverrideTheConnectHostIsTheHostOfTheInterceptor() throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let builder = ApproovClientConnection.usingTLSBackedByNIOSSL(on: group)
            .withTLS(serverHostnameOverride: "grpc.example.com")
            .withTLS(serverHostnameOverride: nil)
        let connection = builder.connect(host: "api.example.com", port: 443)
        defer { try? connection.close().wait() }
        let interceptor: ApproovClientInterceptor<InterceptorTestPayload, InterceptorTestPayload> = builder.makeInterceptor()
        XCTAssertEqual(interceptor.hostname, "api.example.com")
    }

    func testTheOverrideOfATLSConfigurationIsRead() throws {
        let withOverride = GRPCTLSConfiguration.makeClientConfigurationBackedByNIOSSL(hostnameOverride: "grpc.example.com")
        XCTAssertEqual(ApproovClientConnection.serverHostnameOverride(of: withOverride), "grpc.example.com")
        XCTAssertNil(ApproovClientConnection.serverHostnameOverride(of: GRPCTLSConfiguration.makeClientConfigurationBackedByNIOSSL()))

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let builder = ApproovClientConnection.usingTLS(with: withOverride, on: group)
        let connection = builder.connect(host: "192.0.2.1", port: 443)
        defer { try? connection.close().wait() }
        let interceptor: ApproovClientInterceptor<InterceptorTestPayload, InterceptorTestPayload> = builder.makeInterceptor()
        XCTAssertEqual(interceptor.hostname, "grpc.example.com")
    }
}
