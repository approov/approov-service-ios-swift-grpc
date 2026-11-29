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
import GRPC
import NIO
import os.log

public class ApproovClientInterceptor<Request, Reply>: ClientInterceptor<Request, Reply> {

    // hostname/domain for which to add an Approov token to every GRPC request
    let hostname: String

    // port of the channel, or nil for the default port of the scheme
    let port: Int?

    // true only if the channel uses TLS
    let usesTLS: Bool

    /// Creates an interceptor for the calls on one channel.
    ///
    /// - Parameters:
    ///   - hostname: the host name that you give to `connect(host:port:)`.
    ///   - port: the port that you give to `connect(host:port:)`. The SDK URL and the signed target URI leave
    ///     out the default port of the scheme (443 with TLS, 80 without). Nil means the default port.
    ///   - usesTLS: true only if the channel uses TLS. The SDK gets "https://<host>" for a channel with TLS
    ///     and "http://<host>" for a channel without TLS. A channel without TLS gets no Approov change.
    public init(hostname: String, port: Int? = nil, usesTLS: Bool) {
        self.hostname = hostname
        self.port = port
        self.usesTLS = usesTLS
    }

    @available(*, unavailable, message: "Use init(hostname:port:usesTLS:)")
    public init(hostname: String) {
        fatalError("Use init(hostname:port:usesTLS:)")
    }

    public override func send(
        _ part: GRPCClientRequestPart<Request>,
        promise: EventLoopPromise<Void>?,
        context: ClientInterceptorContext<Request, Reply>
    ) {
        switch part {
        // The (user-provided) request headers, these are sent at the start of each RPC.
        case var .metadata(headers):
            do {
                // context.path is the RPC path (e.g. "/package.Service/Method") and is passed through
                // so message signing can include the @path / @target-uri derived components.
                headers = try ApproovService.updateRequestHeaders(headers: headers, hostname: hostname, path: context.path,
                                                                  port: port, usesTLS: usesTLS)
                // Forward the request part to the next interceptor.
                context.send(.metadata(headers), promise: promise)
            } catch {
                let message = "ApproovService: request rejected before send for \(hostname): \(error.localizedDescription)"
                ApproovService.log(.error, message)
                // Fail the send promise for a caller that supplied one. grpc-swift itself passes nil.
                promise?.fail(error)
                // End the call with UNAVAILABLE and the error as the cause. The metadata is not forwarded, so
                // nothing is sent, and the end of the call closes the pipeline.
                context.receive(.end(GRPCStatus(code: .unavailable, message: message, cause: error), [:]))
            }

        // The request message and metadata (ignored here). For unary and server-streaming RPCs we
        // expect exactly one message, for client-streaming and bidirectional streaming RPCs any number
        // of messages is permitted.
        case .message:
            // Forward the request part to the next interceptor.
            context.send(part, promise: promise)

        // The end of the request stream: must be sent exactly once, after which no more messages may
        // be sent.
        case .end:
            // Forward the request part to the next interceptor.
            context.send(part, promise: promise)
        }
    }

}
