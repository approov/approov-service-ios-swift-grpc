# Approov Service for gRPC-Swift

![Swift](https://img.shields.io/badge/Swift-5.8%2B-F05138?logo=swift&logoColor=white)
![iOS](https://img.shields.io/badge/iOS-12%2B-000000?logo=apple&logoColor=white)
![SwiftPM](https://img.shields.io/github/v/tag/approov/approov-service-ios-swift-grpc?logo=swift&logoColor=white&label=SwiftPM&color=F05138)
![Message Signing](https://img.shields.io/badge/Message%20Signing-RFC%209421-1f6feb)
![Build](https://github.com/approov/approov-service-ios-swift-grpc/actions/workflows/build_and_test.yml/badge.svg)

This package adds [Approov](https://www.approov.io) to an iOS app that uses [`gRPC-Swift`](https://github.com/grpc/grpc-swift). After you initialize it, the package adds an Approov token to each gRPC call that your app sends to your API domains through an `ApproovClientInterceptor`. The token, a signed JWT, provides proof of attestation. Your backend checks it to decide whether to accept or reject the call.

The package also checks the TLS connection of each channel that you build with `ApproovClientConnection`. A channel to one of your API domains connects only if both the operating system and the pins in your Approov account trust the connection. [Pin checking](ADVANCED.md#pin-checking) has the details.

## BEFORE YOU START

You need:

* an Approov account, trial or paid, and its account ID
* your API domains [added to Approov](https://docs.approov.io/getting-started/add-api-domains/). The package adds a token only to calls to these domains.

Then follow the steps below:

1. [Add the dependency](#adding-the-dependency).
2. [Initialize](#initializing) `ApproovService` with your account ID.
3. [Make your calls](#making-calls) through an `ApproovClientConnection` channel and an `ApproovClientInterceptor`.
4. [Look in the debug log](ADVANCED.md#diagnostics) to see that each call receives a token.
5. [Register your app and check tokens on your backend](#next-steps). Until your backend checks the token, your API is not protected.

The [quickstart](https://github.com/approov/quickstart-ios-swift-grpc) has a step-by-step example app. Optional features are in [ADVANCED.md](ADVANCED.md). Every method is in [REFERENCE.md](REFERENCE.md).

## ADDING THE DEPENDENCY

In Xcode, choose `File > Add Package Dependencies...`, enter `https://github.com/approov/approov-service-ios-swift-grpc.git`, choose the dependency rule `Up to Next Major Version` from `3.7.0`, and add the `ApproovGRPC` product to your app target.

In a `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/approov/approov-service-ios-swift-grpc.git", from: "3.7.0")
],
targets: [
    .target(
        name: "YourApp",
        dependencies: [
            .product(name: "ApproovGRPC", package: "approov-service-ios-swift-grpc")
        ]
    )
]
```

The package supports iOS 12 or later. It depends on the closed-source [Approov iOS SDK](https://github.com/approov/approov-ios-sdk) 3.7.0.

## INITIALIZING

Initialize `ApproovService` once, when your app starts, with your Approov account ID. Do this before your app builds its first channel. A channel that you build before `initialize` connects without Approov pin checking for its whole life.

```swift
import ApproovGRPC
import os.log

do {
    // your Approov account ID, from your onboarding email or "approov sdk -getConfigString"
    try ApproovService.initialize(config: "<your-approov-account-id>")
} catch {
    // the value was not a valid account ID; run without Approov rather than not at all
    os_log("Approov initialization failed; starting in bypass mode: %@", error.localizedDescription)
    try? ApproovService.initialize(config: "")
}
// then configure, after initialize (which resets the configuration), for example:
// ApproovService.setTokenHeader(header: "Authorization", prefix: "Bearer ")
```

If `initialize` throws, the example starts the package in **bypass mode**, by initializing with `""`. In bypass mode the package sends calls without Approov protection. Make your configuration calls after `initialize`, because each `initialize` resets the configuration to its defaults. See [initialize, then configure](ADVANCED.md#initialize-then-configure).

## MAKING CALLS

Build the channel with `ApproovClientConnection` in place of `ClientConnection`:

```swift
import ApproovGRPC
import GRPC

let channel = ApproovClientConnection.usingTLSBackedByNIOSSL(on: group)
    .connect(host: hostname, port: port)
```

Then give each protected call an `ApproovClientInterceptor` through the interceptor factory that `protoc` generated for your service. Types that start with `Your_` are generated:

```swift
class ClientInterceptorFactory: Your_YourClientInterceptorFactoryProtocol {
    let hostname: String
    let port: Int

    init(hostname: String, port: Int) {
        self.hostname = hostname
        self.port = port
    }

    func makeUnprotectedInterceptors() -> [ClientInterceptor<Your_UnprotectedRequest, Your_UnprotectedReply>] {
        return []
    }

    func makeProtectedInterceptors() -> [ClientInterceptor<Your_ProtectedRequest, Your_ProtectedReply>] {
        return [ApproovClientInterceptor<Your_ProtectedRequest, Your_ProtectedReply>(hostname: hostname, port: port, usesTLS: true)]
    }
}

let client = Your_YourClient(channel: channel, interceptors: ClientInterceptorFactory(hostname: hostname, port: port))
```

Pass the bare host name and the port, the same values that you give to `connect(host:port:)`, and `usesTLS: true` because the channel uses TLS. On a channel without TLS, the package makes no Approov change to a call. The interceptor adds the token header to the call metadata and can substitute [secure strings](ADVANCED.md#secure-strings).

## CUSTOMIZING THE BEHAVIOUR

[ADVANCED.md](ADVANCED.md) explains how the package behaves and how to customize it:

* [What each call carries](ADVANCED.md#what-each-call-carries), and [what happens when a token fetch fails](ADVANCED.md#what-happens-by-default)
* [Service mutators](ADVANCED.md#service-mutators), which change those decisions, for example `ApproovService.setServiceMutator(.ALWAYS_PROCEED)`
* [Message signing](ADVANCED.md#message-signing), which you install with one call, for example `ApproovDefaultMessageSigning.combined(decisions: .ALWAYS_PROCEED)`. A backend can check the install signature only when the Approov token carries the install public key. Your account turns this on with `approov policy -setInstallPubKey on`. See [installation message signing](https://docs.approov.io/operations/message-signing/installation/).
* [Header names](ADVANCED.md#header-names), [secure strings](ADVANCED.md#secure-strings), [token binding](ADVANCED.md#token-binding) and [excluding URLs](ADVANCED.md#excluding-urls)
* [What gRPC cannot do](ADVANCED.md#what-grpc-cannot-do), and [diagnostics](ADVANCED.md#diagnostics)

## NEXT STEPS

1. [Register your app's signing certificate](https://docs.approov.io/getting-started/add-app-signing-certificates/), so that your release builds pass attestation.
2. [Check tokens on your backend](https://docs.approov.io/getting-started/integrate-backend/), and signatures if you installed message signing. This is the step that protects your API.
3. [Go live](https://docs.approov.io/getting-started/go-live/). Monitor first, then let your backend reject calls without a valid token.

## UPGRADING FROM 3.5.x

Read the [changelog](CHANGELOG.md) for the full list of changes. Test your app and backend together.

* `prefetch()` and `proceedOnNetworkFail` are removed. To send calls after a network failure, use `setServiceMutator(.ALWAYS_PROCEED)`.
* The minimum iOS version is 12.0.
