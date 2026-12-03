# Changelog

All notable changes to this package will be documented in this file.

The format is based on Keep a Changelog and this project adheres to Semantic Versioning.

## [3.7.1]

### Fixed
- The `@query` component is now `?`, as RFC 9421 requires for a request with no query.

## [3.7.0] - 2026-11-30

Changes since 3.5.4. Entries marked **Breaking** need a source change.

### Changed
- Uses Approov iOS SDK 3.7.0, which requires iOS 12.0 or later. The minimum iOS version is now 12.0.
- A failed token fetch only affects calls to your Approov API domains, the hosts in your pin set. Calls to other hosts are sent unchanged.
- `NO_APPROOV_SERVICE` sends the call with an empty token header, and the trace header when the SDK gives one.
- With `setUseApproovStatusIfNoToken(shouldUse: true)` the token header holds the status name, such as `NO_NETWORK`, and network failures proceed instead of failing.
- A failed secure string fetch no longer fails the call. The status name replaces the key, such as `Api-Key: REJECTED`. A value that is not a secure string key (`UNKNOWN_KEY`) stays as your app wrote it. See [secure strings](ADVANCED.md#secure-strings).
- Secure strings are substituted only after a token fetch with `SUCCESS` or `UNPROTECTED_URL`, so APIs added with `-noApproovToken` receive their secure strings.
- Error messages name the status as the SDK does, such as `REJECTED` or `NO_NETWORK`.
- `getLastARC()` returns the ARC of the last fetch the package made and makes no fetch of its own.
- Every log line follows `setLoggingLevel`, and the loggable token is logged at `DEBUG` only.
- The log line of a secure string fetch shows the rejection reasons when the SDK gives them.
- Pins are matched to a host regardless of case and a trailing dot, against the certificate chain that trust evaluation built. A domain with no pins and no Managed Trust Roots connects on OS trust with one warning. See [pin checking](ADVANCED.md#pin-checking).
- A message signature is made for each selected algorithm. A missing install or account signature is logged as a warning once per process, and a call sent unsigned as an error once per process. Later occurrences are logged at debug level.
- Message signatures take their `created` and `expires` times from `getServerAdjustedCurrentTimeMS()`.
- When the package fails a call, it sends nothing and ends the call with the status `UNAVAILABLE`. The status message tells the error and the status `cause` is the `ApproovError`. See [errors your app can see](ADVANCED.md#errors-your-app-can-see).
- **Breaking:** `updateRequestHeaders(headers:hostname:path:port:usesTLS:)` and the `ApproovRequest` initializer now require `usesTLS`. Set it to `true` only when the channel uses TLS. With `false`, the package makes no Approov change.

### Added
- The `port` parameter of `ApproovClientInterceptor`. A port other than `443` goes into the URL that the package gives the SDK. The signed `@target-uri` and `@authority` have no port, because grpc-swift sends `:authority` without one.
- `makeInterceptor()` on an `ApproovClientConnection` builder gives an `ApproovClientInterceptor` for the channel that the builder made.
- The standard mutators `.CLOSE_FAILURE`, the default, which keeps the 3.5.x decisions, and `.ALWAYS_PROCEED`, which never aborts a call because of its token fetch. Install one with `ApproovService.setServiceMutator(.ALWAYS_PROCEED)`. See [what happens by default](ADVANCED.md#what-happens-by-default).
- `ApproovDefaultMessageSigning.combined()` and `combined(decisions:)` give a signer that adds both the install and the account signature and makes the decisions you pass, for example `ApproovDefaultMessageSigning.combined(decisions: .ALWAYS_PROCEED)`. See [message signing](ADVANCED.md#message-signing).
- `SignatureParametersFactory.setUseInstallAndAccountMessageSigning()` adds the account signature to the install signature.
- The names shared by all Approov packages: `setTokenHeader(header:prefix:)`, `getTokenHeader()`, `getTokenPrefix()`, `setTraceIDHeader(header:)`, `getTraceIDHeader()`, `isApproovServiceEnabled()`, `isApproovProtectionEnabled()`, `setInstallAttributes(_:)` and `setLoggingLevel(_:)`.
- `ApproovService.getServerAdjustedCurrentTimeMS()`, the current time adjusted to the Approov servers' clock where the Approov SDK provides it, otherwise the device clock.

### Deprecated
- `approovTokenHeaderAndPrefix`, `setApproovTraceIDHeader(header:)`, `getApproovTraceIDHeader()`, `setInstallAttributes(attrs:)` and the `loggingLevel` property. Use the shared names above.
- `ApproovServiceMutatorDefault`. Use `.DEFAULT`, as in `ApproovService.setServiceMutator(.DEFAULT)`.
- `ApproovClientInterceptor(hostname:)`, which assumes a channel with TLS on the default port, as in 3.5.4. Use `ApproovClientInterceptor(hostname:port:usesTLS:)`. The package gives the SDK `https://<host>` for a channel with TLS and `http://<host>` for a channel without TLS. On a channel without TLS, the SDK answers `BAD_URL` for your API domains, and the call fails under `.CLOSE_FAILURE` and goes out with no Approov change under `.ALWAYS_PROCEED`.

### Removed
- **Breaking:** `prefetch()` and `proceedOnNetworkFail`, which had no effect. To send calls after a network failure, use `setServiceMutator(.ALWAYS_PROCEED)`.

### Fixed
- Calls in flight at the same time with different binding header values each receive a token bound to their own value.
- The signed target URI and authority are in lowercase and have no port, as in the `:authority` that grpc-swift sends.
- An IPv6 address without brackets, such as `::1`, gets brackets in the URL that the package gives the SDK and in the signed authority. The package does not read a port from it.
- A TLS handshake whose trust evaluation fails now fails instead of waiting.
- The interceptor fetches the token off the event loop. Other calls and connections on the loop no longer stop while a token is fetched, and the messages of a call wait until its metadata has gone.
- `combined(decisions:)` given a signer uses only that signer's decisions, so a call is no longer signed twice. A mutator that calls the signer from its own `handleInterceptorProcessedRequest` no longer loops.
- `ApproovClientConnection.usingPlatformAppropriateTLS(for:)` uses the NIOSSL TLS backend for every event loop group. With a `NIOTSEventLoopGroup` it chose Network.framework, and `connect(host:port:)` crashed. `usingTLS(with:on:)` stops with a clear message for a Network.framework configuration.
- `withConnectivityStateDelegate(_:executingOn:)` calls the delegate on the given queue.
- With a server hostname override, a channel checks the certificate and the pins for the override, and `makeInterceptor()` takes the override as its host. It used the host given to `connect(host:port:)`, so a handshake to an IP address failed, and the token and signatures were for a host other than the `:authority` that grpc-swift sends.

## [3.5.4] - 2026-11-29

### Added
- **`ApproovServiceMutator`** — a request-mutator / decision-override system that lets callers customize the per-status fail-closed behaviour, the Approov token header value, header substitution, and post-processing of a request. `setServiceMutator(_:)` / `getServiceMutator()` install and read the active mutator (pass `nil` to restore the default). The default mutator is fail-closed for all fetch statuses except, per operation: `SUCCESS` everywhere; `NO_APPROOV_SERVICE` / `UNKNOWN_URL` / `UNPROTECTED_URL` on the **token fetch**, where proceeding without a token is a coherent degraded state; and `UNKNOWN_KEY` on the **secure-string** operations, where the key is simply not defined for the account. `NO_APPROOV_SERVICE` is deliberately *not* an exception on secure-string substitution: with no secret resolvable the only alternative to failing is sending the lookup key as the credential, so it fails closed.
- **HTTP message signing (RFC 9421)** via `ApproovDefaultMessageSigning`, installable as a service mutator. It adds `Signature` / `Signature-Input` headers (RFC 8941 byte-sequence form) over the gRPC derived components (`@method`, `@target-uri`, ...), the Approov token and trace-ID headers, and any configured optional headers. Body digest is **not** applicable to gRPC and is not generated. Signing is **fail-open**: only an unsupported algorithm (or a *required* body digest, which gRPC cannot produce) fails closed; every other signing failure proceeds unsigned and logs at error level.
- Common service-interface methods to match the other Approov service layers: `isInitialized()`, `setApproovTraceIDHeader(header:)` / `getApproovTraceIDHeader()`, `setUseApproovStatusIfNoToken(shouldUse:)` / `getUseApproovStatusIfNoToken()`, `getAccountMessageSignature(message:)` / `getInstallMessageSignature(message:)`, `addExclusionURLRegex(urlRegex:)` / `removeExclusionURLRegex(urlRegex:)`, and `ApproovLogLevel` + `loggingLevel`.
- `updateRequestHeaders(headers:hostname:path:)` now accepts the RPC path so message signing can include the `@path` / `@target-uri` derived components; `ApproovClientInterceptor` forwards `context.path` automatically.
- Added `README.md`, `USAGE.md`, and `REFERENCE.md` documentation files for the service layer.

### Changed
- Decoupled `approov-ios-sdk` as a direct Swift Package Manager package dependency instead of using a local binary target, removing the need for a SHA256 checksum and preventing target conflicts when using multiple Approov service layers.
- Modified `ApproovService.initialize(config:comment:)` to accept the optional `comment` parameter and pass it to the native SDK unchanged.
- Updated `initialize` error handling to catch and ignore Swift-bridged `Foundation._GenericObjCError` exceptions from native SDK same-config re-initialization.
- Modified `setInstallAttributes` to invoke `Approov.setInstallAttrsInToken(attrs)` on the platform SDK.
- Request processing now routes through the active `ApproovServiceMutator` (token decision, header substitution, processed-request hook). Network-failure handling follows the default mutator and `setUseApproovStatusIfNoToken` rather than `proceedOnNetworkFail`.
- The active service mutator is reset to the default on every successful `initialize(...)`.
- Added a dependency on `swift-http-structured-headers` (`RawStructuredFieldValues`) for the RFC 9421 structured-field serialization used by message signing.

### Deprecated
- `proceedOnNetworkFail` is now a no-op retained only for source compatibility. Use a custom `ApproovServiceMutator` and/or `setUseApproovStatusIfNoToken(shouldUse:)` instead.
- `getMessageSignature(message:)` is retained as an alias for `getAccountMessageSignature(message:)`; prefer the explicit account / install accessors.

### Fixed
- `@authority` and `@target-uri` no longer double-prefix the scheme when the interceptor is constructed with a scheme-bearing hostname. The documented integration passes a bare host, but the exclusion matcher already tolerated both forms and the signing components did not, so `"https://api.example.com"` produced a `@target-uri` of `https://https://api.example.com/...` — a signature base no backend can reconstruct. Note the known limitation now recorded alongside it: a gRPC endpoint on a **non-default port** is not represented in `@target-uri`, because the port is given to `connect(host:port:)` and never reaches the interceptor, so message signing is supported on default-port endpoints only.
- Secure-string substitution now runs even when the token fetch produced no token for a *protected* domain (in practice `NO_APPROOV_SERVICE`), so the substitution handler's own policy applies and fails the request closed rather than forwarding the lookup key as the credential. Domains the SDK reports as `UNKNOWN_URL` / `UNPROTECTED_URL` are still forwarded entirely unmodified, because resolving a placeholder for a host Approov neither tokenizes nor pins is the exposure this rule prevents.
- `isApproovEnabled()` reads the initialization flag under the initialization lock. It was an unsynchronised read of a `static var` from NIO event loops, the pinning callback queue and application threads, and `initialize()` clears the flag before resetting state and setting it again — so a request landing in that window was forwarded without a token, and a handshake in that window skipped Approov pinning.
- The client interceptor logs at error when a request is rejected before send. grpc-swift's own invocation path passes `promise: nil`, so `promise?.fail(error)` is a no-op there and the `ApproovError` — including a rejection ARC — was otherwise discarded, leaving the caller only a cancelled RPC.
- Message signing now fully conforms to the cross-layer fail-open policy: a signature-base build failure and a `Signature`/`Signature-Input` serialization failure now log at error level and proceed **unsigned** instead of aborting the request, matching the existing install/account/base64/ASN.1 fail-open paths. Only an unsupported algorithm still fails closed (gRPC produces no body digest).
- `ApproovClientInterceptor.send(_:promise:context:)` no longer completes the same `EventLoopPromise` twice on a request-mutation failure. It previously called `promise?.fail(error)` and then `context.cancel(promise: promise)` with the already-failed promise, which traps in SwiftNIO and could crash the client on a token-fetch/attestation failure; it now cancels with a fresh (`nil`) promise.
- The trace-ID header is now emitted with an empty value (rather than omitted) when the SDK returns an empty trace ID on a protected request, providing backend evidence that Approov processing occurred (matches the token-header behaviour).

### Security
- TLS pinning is applied by `ApproovPinningVerifier`, new in this release: pin matching reads the current live Approov pins via `Approov.getPins`, and no blocking `prefetch()` is performed inside the handshake. Approov pin matching is skipped, with full OS certificate-chain validation still applied by NIOSSL, in two cases: empty-config **bypass mode**, logged at info because it is a configuration choice; and while the service layer is **not initialized**, logged at **error** because a channel built before `initialize()` completes handshakes without Approov pinning for its lifetime. The handshake is deliberately not failed in the second case, since that would break applications that build channels during startup — see USAGE.md "Initialize before creating channels". Pins are enforced at handshake time, so a tightened pin set takes effect on the next (re)connection; long-lived channels are not forcibly torn down.

## [3.5.3] - 2026-01-15

### Added
- Added `getLastARC` method to expose the last Attestation Response Code.
- Exposed application install attributes to the service layer.
- Updated underlying Approov iOS SDK to version 3.5.3.

## [3.5.0] - 2025-11-20

### Changed
- Updated underlying Approov iOS SDK dependency to version 3.5.0.

## [3.3.0] - 2025-06-10

### Changed
- Updated underlying Approov iOS SDK dependency to version 3.3.0.
