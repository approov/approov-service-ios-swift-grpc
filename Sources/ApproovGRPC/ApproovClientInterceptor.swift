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
import NIOConcurrencyHelpers
import NIOHPACK

/// Adds Approov to the calls on one channel. While the token of a call is fetched, the interceptor holds back the
/// messages of the call. Make a new interceptor for each call, in the interceptor factory that protoc generates.
/// An interceptor that several calls share in parallel holds back the messages of all of them while one token is
/// fetched, and processes the metadata of a later call on the event loop.
public class ApproovClientInterceptor<Request, Reply>: ClientInterceptor<Request, Reply> {

    // hostname/domain for which to add an Approov token to every GRPC request
    let hostname: String

    // port of the channel, or nil for the default port of the scheme
    let port: Int?

    // true only if the channel uses TLS
    let usesTLS: Bool

    // A request part that waits for the Approov processing of the call metadata
    private typealias WaitingPart = (part: GRPCClientRequestPart<Request>, promise: EventLoopPromise<Void>?,
                                     context: ClientInterceptorContext<Request, Reply>)

    // The request parts that wait for the Approov processing of the call metadata, or nil when no processing is
    // in progress. Guarded by lock.
    private var waitingParts: [WaitingPart]?
    private let lock = NIOLock()

    /// Creates an interceptor for the calls on one channel.
    ///
    /// - Parameters:
    ///   - hostname: the host name that you give to `connect(host:port:)`.
    ///   - port: the port that you give to `connect(host:port:)`. The SDK URL leaves out the default port of the
    ///     scheme (443 with TLS, 80 without). Nil means the default port.
    ///   - usesTLS: true only if the channel uses TLS. The SDK gets "https://<host>" for a channel with TLS
    ///     and "http://<host>" for a channel without TLS. A channel without TLS gets no Approov change.
    public init(hostname: String, port: Int? = nil, usesTLS: Bool) {
        self.hostname = hostname
        self.port = port
        self.usesTLS = usesTLS
    }

    /// Creates an interceptor for a channel with TLS on the default port, as in 3.5.4.
    @available(*, deprecated, message: "Pass usesTLS: the channel's TLS choice. This initializer assumes TLS.")
    public convenience init(hostname: String) {
        self.init(hostname: hostname, usesTLS: true)
    }

    public override func send(
        _ part: GRPCClientRequestPart<Request>,
        promise: EventLoopPromise<Void>?,
        context: ClientInterceptorContext<Request, Reply>
    ) {
        switch part {
        // The (user-provided) request headers, these are sent at the start of each RPC.
        case let .metadata(headers):
            // The token fetch can wait for the network, so it runs off the event loop, which serves every call
            // and connection of its channels. The metadata is processed in place on an EmbeddedEventLoop, which
            // has no thread of its own to come back to, and while another call that shares this interceptor
            // waits for its own processing, so that the parts waiting for that call stay as they are.
            let busy = lock.withLock { () -> Bool in
                guard waitingParts == nil else {
                    return true
                }
                if !(context.eventLoop is EmbeddedEventLoop) {
                    waitingParts = []
                }
                return false
            }
            if busy || context.eventLoop is EmbeddedEventLoop {
                send(result: processedHeaders(headers, path: context.path), promise: promise, context: context)
                return
            }
            let path = context.path
            DispatchQueue.global(qos: .userInitiated).async {
                let result = self.processedHeaders(headers, path: path)
                context.eventLoop.execute {
                    self.finish(result, promise: promise, context: context)
                }
            }

        // The request messages and the end of the request stream wait while the metadata is processed, so they
        // reach the transport after it, in the order that the app sent them.
        case .message, .end:
            let waiting = lock.withLock { () -> Bool in
                guard waitingParts != nil else {
                    return false
                }
                waitingParts?.append((part, promise, context))
                return true
            }
            if !waiting {
                context.send(part, promise: promise)
            }
        }
    }

    /// Adds Approov to the call metadata.
    private func processedHeaders(_ headers: HPACKHeaders, path: String) -> Result<HPACKHeaders, Error> {
        // the RPC path (e.g. "/package.Service/Method") lets message signing cover @path and @target-uri
        return Result {
            try ApproovService.updateRequestHeaders(headers: headers, hostname: hostname, path: path,
                                                   port: port, usesTLS: usesTLS)
        }
    }

    /// Sends the processed metadata, or fails the call, and then sends the parts that waited for it. Runs on the
    /// event loop of the call.
    private func finish(_ result: Result<HPACKHeaders, Error>, promise: EventLoopPromise<Void>?,
                        context: ClientInterceptorContext<Request, Reply>) {
        let parts = lock.withLock { () -> [WaitingPart] in
            defer { waitingParts = nil }
            return waitingParts ?? []
        }
        send(result: result, promise: promise, context: context)
        // A part of a call that failed goes to its closed pipeline, which fails the part's promise.
        for waiting in parts {
            if waiting.context.eventLoop.inEventLoop {
                waiting.context.send(waiting.part, promise: waiting.promise)
            } else {
                waiting.context.eventLoop.execute {
                    waiting.context.send(waiting.part, promise: waiting.promise)
                }
            }
        }
    }

    /// Sends the processed metadata, or fails the call.
    private func send(result: Result<HPACKHeaders, Error>, promise: EventLoopPromise<Void>?,
                      context: ClientInterceptorContext<Request, Reply>) {
        switch result {
        case let .success(headers):
            context.send(.metadata(headers), promise: promise)
        case let .failure(error):
            let message = "ApproovService: request rejected before send for \(hostname): \(error.localizedDescription)"
            ApproovService.log(.error, message)
            // Fail the send promise for a caller that supplied one. grpc-swift itself passes nil.
            promise?.fail(error)
            // End the call with UNAVAILABLE and the error as the cause. Nothing is sent, and the end of the call
            // closes the pipeline.
            context.receive(.end(GRPCStatus(code: .unavailable, message: message, cause: error), [:]))
        }
    }

}
