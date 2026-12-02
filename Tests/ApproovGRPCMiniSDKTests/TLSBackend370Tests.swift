import XCTest
import GRPC
import NIOCore
import NIOPosix
#if canImport(Network)
import NIOTransportServices
#endif
@testable import ApproovGRPC

/// The package checks pins with a NIOSSL verification callback, so every builder it gives uses the NIOSSL TLS
/// backend. grpc-swift stops the process if that callback is set on a 'Network.framework' configuration.
final class TLSBackend370Tests: XCTestCase {

    #if canImport(Network)
    func testPlatformAppropriateTLSConnectsWithANIOTSGroup() throws {
        let group = NIOTSEventLoopGroup(loopCount: 1)
        defer { try? group.syncShutdownGracefully() }
        // grpc-swift would choose Network.framework for this group, and connect would stop the process
        let connection = ApproovClientConnection.usingPlatformAppropriateTLS(for: group)
            .connect(host: "grpc.example.com", port: 443)
        try connection.close().wait()
    }

    func testNetworkFrameworkConfigurationIsRecognised() {
        let network = GRPCTLSConfiguration.makeClientConfigurationBackedByNetworkFramework()
        XCTAssertTrue(ApproovClientConnection.usesNetworkFramework(network))
    }
    #endif

    func testPlatformAppropriateTLSConnectsWithAMultiThreadedGroup() throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let connection = ApproovClientConnection.usingPlatformAppropriateTLS(for: group)
            .connect(host: "grpc.example.com", port: 443)
        try connection.close().wait()
    }

    func testNIOSSLConfigurationIsAccepted() throws {
        let nio = GRPCTLSConfiguration.makeClientConfigurationBackedByNIOSSL()
        XCTAssertFalse(ApproovClientConnection.usesNetworkFramework(nio))
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let connection = ApproovClientConnection.usingTLS(with: nio, on: group).connect(host: "grpc.example.com", port: 443)
        try connection.close().wait()
    }
}
