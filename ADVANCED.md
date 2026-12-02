# Advanced Options

A standard integration needs nothing from this document. You add the dependency, initialize, and use an `ApproovClientConnection` channel with an `ApproovClientInterceptor`, as the [README](README.md) shows. The options below change the defaults. Every method is in [REFERENCE.md](REFERENCE.md).

## What each call carries

What the interceptor adds to a call depends on the kind of host and on the result of the token fetch for it.

| Call goes to | Token fetch status | What the interceptor adds |
| :--- | :--- | :--- |
| a token-protected API domain | `SUCCESS` | the token header and, when the SDK gives a trace ID, the trace header. Your secure strings, or the [status of each one that failed](#secure-strings). The signatures, once you install [message signing](#message-signing). |
| a secrets-only API domain, added with `approov api -add <domain> -noApproovToken` | `UNPROTECTED_URL` | your secure strings only. No token or trace header, and no signatures. |
| a host not added to Approov | `UNKNOWN_URL` | nothing |
| one of your API domains | a failure status | depends on the [service mutator](#what-happens-by-default) |
| a host not added to Approov | a failure status | nothing |
| one of your API domains, on a channel without TLS | `BAD_URL` | nothing. Under `.CLOSE_FAILURE` the call fails. |

A call that goes ahead after a failed token fetch carries an empty token header, or the [status name](#sending-the-status-in-the-token-header). It carries the trace header when the SDK gives a trace ID, and no secure strings. A host is one of your API domains when it is in the pins of your account. The match ignores case and a trailing dot. The interceptor gives the SDK the URL `https://<host>` for a channel with TLS (`usesTLS: true`) and `http://<host>` for a channel without TLS. The URL has the port only when it is not the default port of the scheme. `makeInterceptor()` on an `ApproovClientConnection` builder gives an interceptor for its channel.

## What happens by default

The interceptor fetches a token when a call sends its metadata. The fetch runs off the event loop, so other calls and connections on the loop go on, and the messages of the call wait until its metadata has gone. It does nothing before `initialize`, in [bypass mode](#bypass-initialization), or for an [excluded URL](#excluding-urls). It then applies the decisions of the installed [service mutator](#service-mutators). The package gives three standard mutators:

* `.CLOSE_FAILURE` keeps the 3.5.x token decisions for your API domains. A failed token fetch fails the call.
* `.ALWAYS_PROCEED` never fails a call because of its token fetch. Your backend is then the enforcement point.
* `.DEFAULT` is the mutator installed out of the box, currently `.CLOSE_FAILURE`. `setServiceMutator(nil)` and each `initialize` that succeeds put it back.

```swift
ApproovService.setServiceMutator(.ALWAYS_PROCEED)
```

| Token fetch status, for one of your API domains | `CLOSE_FAILURE` (default) | `ALWAYS_PROCEED` |
| :--- | :--- | :--- |
| `SUCCESS`, `UNPROTECTED_URL` | proceeds as in the table above | same |
| `NO_APPROOV_SERVICE` | proceeds with an empty token header | same |
| `NO_NETWORK`, `POOR_NETWORK`, `MITM_DETECTED` | fails with `ApproovError.networkingError`, which the user can retry | proceeds with an empty token header |
| any other status, such as `REJECTED` | fails with `ApproovError.permanentError` | proceeds with an empty token header |

A failure status for a host that is not one of your API domains never fails the call under a standard mutator. If the SDK gives no pins, no host is one of your API domains.

### Sending the status in the token header

With `ApproovService.setUseApproovStatusIfNoToken(shouldUse: true)`, a call that proceeds without a token carries the status name, such as `NO_NETWORK`, after any prefix. Under `.CLOSE_FAILURE` the network statuses then proceed instead of failing.

### Errors your app can see

When the package fails a call, it sends nothing and ends the call with the status `UNAVAILABLE`. The status message tells the error, and the status `cause` is the `ApproovError`. The package also logs the message at `.error`.

`ApproovService.updateRequestHeaders(headers:hostname:path:port:usesTLS:)` and the direct methods, such as `fetchToken(url:)`, throw an `ApproovError`. An error that your own mutator throws reaches your app unchanged if it is an `ApproovError`. Any other error becomes `ApproovError.permanentError`.

## Message signing

`ApproovDefaultMessageSigning` adds RFC 9421 message signatures to every call that carries the token header that the package added. Message signing is **off unless you install it**.

```swift
ApproovService.setServiceMutator(ApproovDefaultMessageSigning.combined())
```

`combined()` adds both the install signature, `ecdsa-p256-sha256` with a key unique to the app installation, and the account signature, `hmac-sha256` with the account key. Their members are `install` and `account` in the same `Signature` and `Signature-Input` headers. `combined()` makes the `.CLOSE_FAILURE` decisions. To sign under other decisions, pass them:

```swift
ApproovService.setServiceMutator(ApproovDefaultMessageSigning.combined(decisions: .ALWAYS_PROCEED))
```

Your backend can check the install signature only if the Approov token carries the install public key. Turn that on with `approov policy -setInstallPubKey on`.

The signer is a service mutator, so installing another mutator, `setServiceMutator(nil)` or an `initialize` that succeeds removes it. To choose the signatures yourself, give a signer a factory:

```swift
let factory = ApproovDefaultMessageSigning.generateDefaultSignatureParametersFactory()
    .setUseInstallAndAccountMessageSigning() // or setUseInstallMessageSigning(), setUseAccountMessageSigning()
ApproovService.setServiceMutator(ApproovDefaultMessageSigning().setDefaultFactory(factory))
```

A signer without a factory signs nothing. `putHostFactory(hostName:factory:)` sets a factory for one host. The `created` and `expires` times come from [getServerAdjustedCurrentTimeMS](REFERENCE.md#getserveradjustedcurrenttimems), which follows the Approov servers' clock after the first attestation. The signed target URI and authority are in lowercase and have no port, because grpc-swift sends the `:authority` of a call without the port. Your backend rebuilds them from `:authority` and `:path` as it receives them.

Signing fails open. If the package cannot produce one signature, the call goes ahead with the other one, or unsigned. The package logs a missing signature as a warning once per process. It logs a call sent unsigned as an error once per process, and later occurrences at `.debug`. Only an unsupported signature algorithm fails the call.

Your backend verifies the signatures as [Installation Message Signing](https://docs.approov.io/operations/message-signing/installation/) and [Account Message Signing](https://docs.approov.io/operations/message-signing/account/) describe.

## Header names

By default, the token goes in `Approov-Token` with no prefix, and the trace ID in `Approov-TraceID`. Passing `nil` turns the trace header off.

```swift
ApproovService.setTokenHeader(header: "Authorization", prefix: "Bearer ")
ApproovService.setTraceIDHeader(header: nil)
```

## Bypass initialization

`initialize(config: "")` starts the package in bypass mode. Calls go out without a token or secure strings, and channels connect on OS trust only. A later `initialize` with your account ID turns on protection. An empty account ID after protection is on has no effect.

## Initialize, then configure

Each `initialize` that succeeds resets the configuration: header names, binding header, secure string headers, exclusions, the status option and the service mutator. It does not change the logging level. Make your configuration calls after `initialize`.

Build channels after `initialize`. A TLS handshake before `initialize` uses OS trust only, and the package logs `service layer not initialized: Approov pin matching skipped for <host>` at `.error`. A channel keeps its connections, so a channel that you build early stays without pin checking.

## Token binding

```swift
ApproovService.bindHeader = "Authorization"
```

When a call carries the binding header, the token is bound to a hash of its value, in the `pay` claim. The package finds the header without regard to case. Calls in flight at the same time with different values each receive a token bound to their own value.

## Secure strings

```swift
ApproovService.addSubstitutionHeader(header: "Api-Key", prefix: nil)
```

The interceptor uses the header value, after any prefix, as a secure string key and puts the secure string in its place. It does this only for calls to your API domains, token-protected or secrets-only, after a token fetch with `SUCCESS` or `UNPROTECTED_URL`.

If the secure string fetch fails, the status name replaces the key, such as `Api-Key: REJECTED`. The call is not failed, so a backend that checks the value must expect this. A value that is not a secure string key (`UNKNOWN_KEY`) stays as your app wrote it.

## Excluding URLs

```swift
ApproovService.addExclusionURLRegex(urlRegex: ".*/grpc.health.v1.Health/.*")
```

The interceptor matches the regular expression against `https://<host>[:<port>]<path>`, or `http://<host>[:<port>]<path>` on a channel without TLS. The path is the RPC path, and the port is there only when it is not the default port of the scheme. An excluded call goes out unchanged. Pin checking still applies to its channel.

## Pin checking

A channel from `ApproovClientConnection` checks each TLS handshake in two steps. First the operating system evaluates the certificate chain. Then the package matches the chain that this evaluation built against the pins for the host. The match uses the current pins of your account, so a pin change applies to the next connection.

With `withTLS(serverHostnameOverride:)`, or a TLS configuration that has a `hostnameOverride`, the host is the override. grpc-swift also sends the override as the `:authority` of each call, so `makeInterceptor()` gives an interceptor for the override.

* A host with no pins uses the Managed Trust Roots of your account. If there are none, the channel connects on OS trust, with one warning per host.
* A host that is not in the pins connects on OS trust.
* If the SDK gives no pins, the handshake fails.

## What gRPC cannot do

* **No body digest.** The interceptor sees only the call metadata, so the signatures never cover a body.
* **No redirects.** gRPC does not follow redirects.
* **No Network.framework TLS.** The package checks pins with a NIOSSL verification callback, so every `ApproovClientConnection` builder uses the NIOSSL TLS backend. It works with a `MultiThreadedEventLoopGroup` and with a `NIOTSEventLoopGroup`. `usingPlatformAppropriateTLS(for:)` also uses NIOSSL, and `usingTLS(with:on:)` stops with a precondition failure for a configuration made with `makeClientConfigurationBackedByNetworkFramework`.
* **No pin checking per call.** Pins are checked in the TLS handshake of the channel, which every call on the channel shares. The package therefore never calls `handlePinningShouldProcessRequest(hostname:)`, and a channel from `ApproovClientConnection` checks the pins of every host that has them. For a connection without pin checking, build the channel with `ClientConnection`.

## Service mutators

A service mutator makes the decisions at each step. Implement `ApproovServiceMutator` and override only the hooks that you need. The other hooks keep the `.CLOSE_FAILURE` decisions.

```swift
struct ProceedOnNoNetwork: ApproovServiceMutator {
    func handleInterceptorFetchTokenResult(_ results: ApproovTokenFetchResult, url: String) throws -> Bool {
        if results.status == .noNetwork {
            return true
        }
        return try ApproovCloseFailureMutator.CLOSE_FAILURE.handleInterceptorFetchTokenResult(results, url: url)
    }
}

ApproovService.setServiceMutator(ProceedOnNoNetwork())
```

To sign calls under your own decisions, pass your mutator to `combined(decisions:)` instead of installing it:

```swift
ApproovService.setServiceMutator(ApproovDefaultMessageSigning.combined(decisions: ProceedOnNoNetwork()))
```

The signer asks your mutator for every decision. It calls your `handleInterceptorProcessedRequest` first and signs the call it returns, so a change you make there is covered by the signature. Do not sign in your mutator: a mutator that calls another signer gets every call signed twice. If you pass a signer, only its decisions are used.

`handleInterceptorProcessedRequest(_:changes:)` receives the call metadata after the package changed it. `ApproovRequestMutations` names the headers that the package set.

## Diagnostics

```swift
ApproovService.setLoggingLevel(.debug)
```

At `.debug` the package logs the result of each token fetch, as `ApproovService: update headers <host>: <loggable token>`. The loggable token is a form of the token that is safe to log. `.off` silences the package. The default level is `.info`.
