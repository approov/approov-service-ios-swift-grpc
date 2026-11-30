# Reference

This provides a reference for the public methods and properties defined on `ApproovService` and the types exposed by the Approov Service for gRPC-Swift. These are available when you import the module:

```swift
import ApproovGRPC
```

Most methods either throw an `ApproovError` or return the expected result. The error cases to be aware of are:

- `networkingError`: A temporary networking issue. Offer a retry.
- `rejectionError`: Attestation rejected. Includes ARC and rejection reasons if enabled.
- `permanentError` / `configurationError` / `initializationFailure` / `runtimeError`: Non-retryable in normal flows.

---

## ApproovService

### initialize(config:comment:)
Initializes the SDK with your Approov account ID, from `approov sdk -getConfigString` or your onboarding email. Call `initialize` **once**, when your app starts.

```swift
try ApproovService.initialize(config: "<config-string>")
```

The optional `comment` parameter is passed to the native SDK unchanged.

```swift
try ApproovService.initialize(config: "<config-string>", comment: "options:no-install-key")
```

If an attempt is made to initialize with a **different** non-empty config, an `ApproovError.initializationFailure` is raised. Passing an empty config string bypasses Approov SDK initialization, operating in bypass mode. Each successful `initialize(...)` resets the configuration and the service mutator to the defaults. It does not change the logging level.

### isInitialized()
Returns `true` once an `initialize` succeeded. Returns `true` even for empty-config bypass mode.

```swift
if ApproovService.isInitialized() { /* ... */ }
```

### isApproovEnabled()
Returns whether Approov protection is enabled - i.e. the layer was initialized with a valid, non-empty config. Returns `false` in bypass mode or when not initialized.

```swift
if ApproovService.isApproovEnabled() { /* ... */ }
```

### isApproovServiceEnabled() / isApproovProtectionEnabled()
`isApproovServiceEnabled()` is `true` once any `initialize` succeeded, bypass mode included. `isApproovProtectionEnabled()` is `true` only while Approov protection is active, the same as `isApproovEnabled()`.

### bindHeader
Sets a binding header that must be present on all requests using the Approov service. A hash of the header value is supplied to Approov so the issued token is bound to the value.

```swift
ApproovService.bindHeader = "authorization"
let header = ApproovService.bindHeader
```

> **Important:** Automatic token binding (via `bindHeader`) and manual token binding (via `setDataHashInToken`) must **not** be mixed. Use one mechanism or the other.

### setTokenHeader(header:prefix:) / getTokenHeader() / getTokenPrefix()
Sets the header that carries the Approov token, and an optional prefix such as `"Bearer "`. By default the token is on `Approov-Token` with no prefix. `approovTokenHeaderAndPrefix` is deprecated.

```swift
ApproovService.setTokenHeader(header: "Authorization", prefix: "Bearer ")
```

### setTraceIDHeader(header:) / getTraceIDHeader()
Sets the header that carries the Approov trace ID (default `Approov-TraceID`). Pass `nil` to turn it off. `setApproovTraceIDHeader(header:)` and `getApproovTraceIDHeader()` are deprecated.

```swift
ApproovService.setTraceIDHeader(header: nil)
```

### setUseApproovStatusIfNoToken(shouldUse:) / getUseApproovStatusIfNoToken()
When enabled, a call that proceeds without a token carries the status name, such as `NO_NETWORK`, in the token header. Network failures then proceed instead of failing the call.

```swift
ApproovService.setUseApproovStatusIfNoToken(shouldUse: true)
```

### setServiceMutator(_:) / getServiceMutator()
Installs the `ApproovServiceMutator` that makes the decisions (see [ApproovServiceMutator](#approovservicemutator)). Pass `nil` to restore `.DEFAULT`, which is `.CLOSE_FAILURE`. `initialize(...)` also restores it.

```swift
ApproovService.setServiceMutator(.ALWAYS_PROCEED)   // or nil to reset
```

### addExclusionURLRegex(urlRegex:) / removeExclusionURLRegex(urlRegex:)
Adds or removes a regular expression. The interceptor matches it against `https://<host>[:<port>]<path>`, or `http://<host>[:<port>]<path>` on a channel without TLS, and sends a matching call **without** Approov changes. Note that gRPC pinning still applies to excluded hosts.

```swift
ApproovService.addExclusionURLRegex(urlRegex: ".*/health/.*")
```

### setLoggingLevel(_:)
Sets the logging level: `.off`, `.error`, `.warning`, `.info` (the default) or `.debug`. `.off` silences the package. `initialize` does not change it. The `loggingLevel` property is deprecated.

```swift
ApproovService.setLoggingLevel(.debug)
```

### setDevKey(devKey:)
Sets a development key indicating that the app is a development version.

```swift
ApproovService.setDevKey(devKey: "<dev-key>")
```

### updateRequestHeaders(headers:hostname:path:port:usesTLS:)
Updates a set of `HPACKHeaders` with Approov protection (token header, optional trace-ID header), secure string substitutions, and any mutator-driven processing (including message signing). This is a synchronous blocking method and must not be called from the UI thread. The optional `path` is the RPC path (e.g. `"/package.Service/Method"`). `ApproovClientInterceptor` supplies it automatically from `context.path` so that message signing can include the `@path` / `@target-uri` components. Set `port` to the port of the channel when it is not the default port. You must give `usesTLS`. Set it to `true` only when the channel uses TLS. With `false`, the headers get no Approov change.

```swift
let updatedHeaders = try ApproovService.updateRequestHeaders(headers: headers, hostname: "api.example.com", usesTLS: true)
```

### addSubstitutionHeader(header:prefix:)
Adds a header name to be subject to secure string substitution.

```swift
ApproovService.addSubstitutionHeader(header: "Api-Key", prefix: nil)
```

### removeSubstitutionHeader(header:)
Removes a header previously added for substitution.

```swift
ApproovService.removeSubstitutionHeader(header: "Api-Key")
```

### getDeviceID()
Returns the device ID that Approov uses.

```swift
let deviceId = try ApproovService.getDeviceID()
```

### setDataHashInToken(data:)
Sets the data hash for the next Approov tokens. This is the manual alternative to `bindHeader`. Do not use both.

```swift
ApproovService.setDataHashInToken(data: "<data-to-hash>")
```

### fetchToken(url:)
Performs a token fetch for the given URL. Throws `ApproovError` if the fetch fails.

```swift
let token = try ApproovService.fetchToken(url: "https://example.com/api")
```

### getAccountMessageSignature(message:) / getInstallMessageSignature(message:)
Returns a base64-encoded message signature. It returns `nil` if no signature is available: no prior fetch, the feature is off, or bypass mode. `getAccountMessageSignature` uses the account-specific HMAC-SHA256 key. `getInstallMessageSignature` uses the device install key (ECDSA P-256, ASN.1 DER). An Approov token should always be included in the signed message to prevent replay.

```swift
let accountSig = ApproovService.getAccountMessageSignature(message: "message")
let installSig = ApproovService.getInstallMessageSignature(message: "message")
```

### getMessageSignature(message:)
*Deprecated.* Alias for `getAccountMessageSignature(message:)` that throws `ApproovError` if no signature is available. Prefer the explicit account / install accessors above.

```swift
let signature = try ApproovService.getMessageSignature(message: "message")
```

### fetchSecureString(key:newDef:)
Fetches a secure string with the given key.

```swift
let value = try ApproovService.fetchSecureString(key: "api_key", newDef: nil)
```

### fetchCustomJWT(payload:)
Fetches a custom JWT with the given payload.

```swift
let jwt = try ApproovService.fetchCustomJWT(payload: "{\"claims\":{}}")
```

### precheck()
Performs a precheck to verify if the app will pass attestation. Internally this performs a secure string fetch with an `UNKNOWN_KEY`. Throws `ApproovError` (e.g. `rejectionError` if the app fails attestation).

```swift
try ApproovService.precheck()
```

### getLastARC()
Returns the Attestation Response Code (ARC) of the most recent token, secure string or custom JWT fetch that the package made. It makes no fetch of its own. It returns `""` if there was no fetch since `initialize`, or if the last fetch had no ARC.

```swift
let arc = ApproovService.getLastARC()
```

### setInstallAttributes(_:)
Sets the install attributes token, a signed JWT, for the next token fetches. Throws `ApproovError` if Approov protection is not active. `setInstallAttributes(attrs:)` is deprecated.

```swift
try ApproovService.setInstallAttributes("<signed-jwt>")
```

### getServerAdjustedCurrentTimeMS()
Returns the current time in milliseconds, adjusted to the Approov servers' clock where the SDK provides it, otherwise the device clock. Message signatures take their `created` and `expires` times from it. Throws `ApproovError` if Approov protection is not active.

```swift
let now = try ApproovService.getServerAdjustedCurrentTimeMS()
```

---

## ApproovServiceMutator

`ApproovServiceMutator` is a protocol that lets you override the default decisions made while processing a request and the direct attestation helpers. All methods have default implementations, so you only override the ones you need. Install one with `ApproovService.setServiceMutator(_:)`.

The standard mutators are `.CLOSE_FAILURE` (the default), `.ALWAYS_PROCEED` and `.DEFAULT`. A mutator of your own inherits the `.CLOSE_FAILURE` decisions for each hook it does not override. [What happens by default](ADVANCED.md#what-happens-by-default) has the decisions.

```swift
public protocol ApproovServiceMutator {
    // Direct-fetch result handlers (precheck / fetchToken / fetchSecureString / fetchCustomJWT)
    func handlePrecheckResult(_ approovResults: ApproovTokenFetchResult) throws
    func handleFetchTokenResult(_ approovResults: ApproovTokenFetchResult) throws
    func handleFetchSecureStringResult(_ approovResults: ApproovTokenFetchResult, operation: String, key: String) throws
    func handleFetchCustomJWTResult(_ approovResults: ApproovTokenFetchResult) throws

    // Interceptor hooks
    func handleInterceptorShouldProcessRequest(_ request: ApproovRequest) throws -> Bool
    func handleInterceptorFetchTokenResult(_ approovResults: ApproovTokenFetchResult, url: String) throws -> Bool
    func handleInterceptorHeaderSubstitutionResult(_ approovResults: ApproovTokenFetchResult, header: String) throws -> Bool
    func handleInterceptorProcessedRequest(_ request: ApproovRequest, changes: ApproovRequestMutations) throws -> ApproovRequest

    // Pinning: never called on gRPC, see below
    func handlePinningShouldProcessRequest(hostname: String) -> Bool
}
```

Supporting types: `ApproovRequest` (`hostname`, `headers: HPACKHeaders`, optional `path` and `port`, and the required `usesTLS`), `ApproovUpdateResponse`, `ApproovFetchDecision` (`ShouldProceed` / `ShouldRetry` / `ShouldFail` / `ShouldIgnore`), and `ApproovRequestMutations`. `ApproovServiceMutatorDefault.shared` is deprecated. Use `.DEFAULT`. Note that gRPC has no query-parameter substitution or request body, so those hooks are not present. The package never calls `handlePinningShouldProcessRequest(hostname:)`: pins are checked in the TLS handshake of the channel, which every call on the channel shares, so they cannot change per call. A channel from `ApproovClientConnection` checks the pins of every host that has them. For a connection without pin checking, build the channel with `ClientConnection`.

```swift
ApproovService.setServiceMutator(MyMutator())
```

## ApproovDefaultMessageSigning

`ApproovDefaultMessageSigning` is an `ApproovServiceMutator` that adds RFC 9421 HTTP message signing to Approov-processed gRPC requests. Install it as the service mutator:

```swift
ApproovService.setServiceMutator(ApproovDefaultMessageSigning.combined())
```

`combined()` and `combined(decisions:)` return a signer that adds both the install and the account signature and makes the decisions that you pass, `.CLOSE_FAILURE` by default. `ApproovDefaultMessageSigning()` with a factory from `generateDefaultSignatureParametersFactory()` signs with the install signature only.

It adds `Signature` and `Signature-Input` headers (RFC 8941 byte-sequence form, e.g. `install=:<base64>:`) over the configured components. The default factory signs `@method`, `@target-uri`, the Approov token and trace-ID headers, and the `Authorization` header when present, using install (ECDSA P-256) signing.

- **No body digest:** gRPC carries no buffered body at the interceptor layer, so `Content-Digest` is never generated. (`setBodyDigestConfig` exists for API parity. A *required* digest fails closed.)
- **Fail-open:** if the package cannot produce one signature, the call proceeds with the other one, or unsigned. The package logs a missing signature as a warning once per process. It logs a call sent unsigned as an error once per process, and later occurrences at debug level. The only fail-closed cases are an unsupported algorithm and a required body digest.

Configuration via `SignatureParametersFactory`: `setBaseParameters`, `setUseInstallMessageSigning` / `setUseAccountMessageSigning` / `setUseInstallAndAccountMessageSigning`, `setAddCreated`, `setExpiresLifetime`, `setAddApproovTokenHeader`, `setAddApproovTraceIDHeader`, `addOptionalHeaders`. Per-host factories can be registered with `putHostFactory(hostName:factory:)`.

Useful constants: `ALG_ES256`, `ALG_HS256`, `DIGEST_SHA256`, `DIGEST_SHA512`.

---

## ApproovClientConnection

`ApproovClientConnection` provides factory functions that return a `ClientConnection.Builder` pre-configured to use the `ApproovPinningVerifier` for certificate trust evaluation.

### usingTLSBackedByNIOSSL(on:)
Creates a gRPC connection builder configured to use TLS backed by NIOSSL with Approov pinning.

```swift
let builder = ApproovClientConnection.usingTLSBackedByNIOSSL(on: eventLoopGroup)
```

### makeInterceptor()
Returns an `ApproovClientInterceptor` for the host and port that `connect(host:port:)` used on this builder, with `usesTLS: true`. Call `connect(host:port:)` first.

```swift
let channel = builder.connect(host: "api.example.com", port: 443)
let interceptor: ApproovClientInterceptor<Request, Reply> = builder.makeInterceptor()
```

---

## ApproovClientInterceptor

An interceptor that automatically mutates request metadata to inject Approov tokens, emit the trace-ID header, perform secure string substitutions, and apply any configured message signing. It forwards the RPC path (`context.path`) into request processing so message signing can include the `@path` / `@target-uri` components. Give the `port` of the channel. A port other than the default port of the scheme goes into the SDK URL. The signed `@target-uri` and `@authority` have no port, as grpc-swift sends `:authority` without one. Set `usesTLS` to `true` only when the channel uses TLS. On a channel without TLS, the interceptor makes no Approov change. The interceptor fetches the token off the event loop and holds back the messages of the call until the metadata has gone. Make a new interceptor for each call, in the interceptor factory that protoc generates. The deprecated `ApproovClientInterceptor(hostname:)` assumes a channel with TLS on the default port.

```swift
let interceptor = ApproovClientInterceptor<Request, Reply>(hostname: "api.example.com", port: 8443, usesTLS: true)
```
