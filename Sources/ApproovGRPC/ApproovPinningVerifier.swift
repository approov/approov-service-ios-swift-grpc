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
import CommonCrypto
import Foundation
import NIO
import NIOConcurrencyHelpers
import NIOSSL

class ApproovPinningVerifier {

    private static let rsa2048SPKIHeader:[UInt8] = [
        0x30, 0x82, 0x01, 0x22, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05,
        0x00, 0x03, 0x82, 0x01, 0x0f, 0x00
    ]
    private static let rsa3072SPKIHeader:[UInt8] = [
        0x30, 0x82, 0x01, 0xa2, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05,
        0x00, 0x03, 0x82, 0x01, 0x8f, 0x00
    ]
    private static let rsa4096SPKIHeader:[UInt8] = [
        0x30, 0x82, 0x02, 0x22, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05,
        0x00, 0x03, 0x82, 0x02, 0x0f, 0x00
    ]
    private static let ecdsaSecp256r1SPKIHeader:[UInt8] = [
        0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, 0x06, 0x08, 0x2a, 0x86, 0x48,
        0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00
    ]
    private static let ecdsaSecp384r1SPKIHeader:[UInt8] = [
        0x30, 0x76, 0x30, 0x10, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, 0x06, 0x05, 0x2b, 0x81, 0x04,
        0x00, 0x22, 0x03, 0x62, 0x00
    ]

    // SPKI headers for both RSA and ECC
    private static let spkiHeaders: [String:[Int:Data]] = [
        kSecAttrKeyTypeRSA as String:[
            2048:Data(rsa2048SPKIHeader),
            3072:Data(rsa3072SPKIHeader),
            4096:Data(rsa4096SPKIHeader)
        ],
        kSecAttrKeyTypeECSECPrimeRandom as String:[
            256:Data(ecdsaSecp256r1SPKIHeader),
            384:Data(ecdsaSecp384r1SPKIHeader)
        ]
    ]

    // Security framework validator used to perform the equivalent of NIOSSL's default validation
    var securityFrameworkValidator: SecurityFrameworkValidator

    // Optional user defined custom verification callback for NIOSSL
    var verificationCallback: NIOSSLCustomVerificationCallback?

    init(securityFrameworkValidator: SecurityFrameworkValidator) {
        self.securityFrameworkValidator = securityFrameworkValidator
    }

    init(securityFrameworkValidator: SecurityFrameworkValidator, verificationCallback: @escaping NIOSSLCustomVerificationCallback) {
        self.securityFrameworkValidator = securityFrameworkValidator
        self.verificationCallback = verificationCallback
    }

    /**
     * Verify pinning by evaluating the optional custom verification callback first before checking Approov pinning.
     * If an optional custom verifier is set, this *must* pass for the overall verification to be sucessful.
     *
     * @param certChain is the certificate chain that the peer sent
     * @param promise to complete with the verification result
     */
    func verifyPinning(
        certChain: [NIOSSLCertificate],
        promise: EventLoopPromise<NIOSSLVerificationResult>
    ) -> Void {
        if (self.verificationCallback != nil) {
            let internalPromise: EventLoopPromise<NIOSSLVerificationResult> =
                promise.futureResult.eventLoop.makePromise()
            self.verificationCallback!(certChain, internalPromise)
            internalPromise.futureResult.whenSuccess {result in
                switch result {
                case .certificateVerified:
                    self.verifyApproovPinning(certChain: certChain, promise: promise)
                case .failed:
                    promise.succeed(.failed)
                }
            }
            internalPromise.futureResult.whenFailure {error in
                promise.fail(error)
            }
        } else {
            verifyApproovPinning(certChain: certChain, promise: promise)
        }
    }

    /**
     * Verify Approov pinning. This includes a validation of the security framework as NIOSSL would perform in the
     * absence of a custom verification callback. Every path completes the promise exactly once.
     *
     * @param certChain is the certificate chain that the peer sent
     * @param promise to complete with the verification result
     */
    func verifyApproovPinning(
        certChain: [NIOSSLCertificate],
        promise: EventLoopPromise<NIOSSLVerificationResult>
    ) -> Void {
        // We create a DispatchQueue here to be called back on, as this validation may perform network activity.
        let callbackQueue = DispatchQueue(label: "io.approov.pinningCallbackQueue")
        callbackQueue.async {
            let result: NIOSSLVerificationResult
            do {
                result = try self.evaluateConnection(certChain: certChain)
            } catch {
                ApproovService.log(.error, "ApproovService: Pinning rejection for " +
                    "\(self.securityFrameworkValidator.expectedHostname). \(error.localizedDescription)")
                promise.fail(error)
                return
            }
            promise.succeed(result)
        }
    }

    /**
     * Evaluates the trust of the peer certificate chain and then checks the Approov pins against the chain that
     * trust evaluation built.
     *
     * @param certChain is the certificate chain that the peer sent
     * @return the verification result for the handshake
     * @throws ApproovError.pinningError if trust evaluation fails or the pins cannot be read
     */
    func evaluateConnection(certChain: [NIOSSLCertificate]) throws -> NIOSSLVerificationResult {
        let host = securityFrameworkValidator.expectedHostname
        let trust: SecTrust
        if securityFrameworkValidator.trustRoots == nil || securityFrameworkValidator.trustRoots == .default {
            let evaluated: SecTrust?
            do {
                // This must not be called if different trust roots are set
                evaluated = try securityFrameworkValidator.validateSecurityFramework(certChain: certChain)
            } catch {
                throw ApproovError.pinningError(
                    message: "Error during security framework validation for host \(host): \(error.localizedDescription)")
            }
            guard let evaluated = evaluated else {
                throw ApproovError.pinningError(message: "Certificate Trust Evaluation failure for host \(host)")
            }
            trust = evaluated
        } else {
            trust = try evaluateWithPeerCertificates(certChain: certChain)
        }

        if !ApproovService.isApproovEnabled() {
            // Approov pin matching is skipped. The OS certificate-chain check above has
            // already run, so this is a downgrade to standard TLS, not an unvalidated
            // connection. Two distinct states reach here and they are logged differently
            // on purpose, because only one of them is a deliberate configuration:
            //
            //  - empty-config bypass mode: intended, documented in ADVANCED.md, logged at info.
            //  - the service layer is not initialized (initialize() has not run yet, or it
            //    threw): NOT a configuration choice. A channel built before initialize()
            //    completes handshakes without Approov pinning for the life of that channel.
            //    Failing the handshake instead would break applications that legitimately
            //    build channels at startup, so the connection is allowed - but it is logged
            //    at error, because an unlogged fail-open is indistinguishable from a bug.
            if ApproovService.isInitialized() {
                ApproovService.log(.info, "ApproovService: bypass mode: Approov pin matching skipped for \(host), " +
                    "OS certificate validation applied")
            } else {
                ApproovService.log(.error, "ApproovService: service layer not initialized: Approov pin matching " +
                    "skipped for \(host), only OS certificate validation applied - initialize() before creating channels")
            }
            return .certificateVerified
        }

        // Match pins only against the certificate path that trust evaluation built and validated. That path
        // contains the trust anchor, which servers usually do not send, so a Managed Trust Roots key matches.
        guard let validatedChain = ApproovPinningVerifier.evaluatedCertificateChain(from: trust) else {
            throw ApproovError.pinningError(message: "Error retrieving validated certificate chain for host \(host)")
        }
        return try ApproovPinningVerifier.hasApproovPinMatch(host: host, certChain: validatedChain) ?
            .certificateVerified : .failed
    }

    /**
     * Evaluates a server trust created from the peer certificates. This is used when trust roots other than the
     * default are set.
     *
     * @param certChain is the certificate chain that the peer sent
     * @return the evaluated server trust
     * @throws ApproovError.pinningError if the trust cannot be created or its evaluation fails
     */
    private func evaluateWithPeerCertificates(certChain: [NIOSSLCertificate]) throws -> SecTrust {
        let host = securityFrameworkValidator.expectedHostname
        var peerCertificates: [SecCertificate] = []
        do {
            for cert in certChain {
                let data = try Data(cert.toDERBytes())
                guard let newCert = SecCertificateCreateWithData(nil, data as CFData) else {
                    throw NIOSSLError.failedToLoadCertificate
                }
                peerCertificates.append(newCert)
            }
        } catch {
            throw ApproovError.pinningError(
                message: "Error in server certificate chain check: \(error.localizedDescription)")
        }
        let policy = SecPolicyCreateSSL(true, host as CFString?)
        var serverTrust: SecTrust? = nil
        guard SecTrustCreateWithCertificates(peerCertificates as CFArray, policy, &serverTrust) == errSecSuccess,
              let trust = serverTrust else {
            throw ApproovError.pinningError(message: "Error during certificate trust creation for host \(host)")
        }
        guard SecTrustEvaluateWithError(trust, nil) else {
            throw ApproovError.pinningError(message: "Certificate Trust Evaluation failure for host \(host)")
        }
        return trust
    }

    /**
     * Gets the certificate path that trust evaluation built. Call it only after a successful evaluation.
     * The path excludes peer certificates that are not part of it, and includes the trust anchor.
     *
     * @param trust is the evaluated SecTrust object
     * @return the validated certificate path, or nil if it is not available
     */
    static func evaluatedCertificateChain(from trust: SecTrust) -> [SecCertificate]? {
        if #available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *) {
            guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], !chain.isEmpty else {
                return nil
            }
            return chain
        }
        // The protocol call reaches the per-index accessor of earlier OS versions without a deprecation warning
        return (LegacyCertificateChain.self as LegacyCertificateChainReading.Type).certificateChain(of: trust)
    }

    /**
     * Checks whether a validated certificate chain contains a match to the current Approov pins.
     *
     * Use the current live Approov pins. The Approov SDK refreshes its configuration out-of-band after an
     * attestation or token fetch, so the pin set reflects any dynamic pin update for the app. This check runs
     * during the TLS handshake, so a changed pin set takes effect on the next (re)connection.
     *
     * @param host for which to check pinning
     * @param certChain is the certificate path that trust evaluation built
     * @return Bool true if the connection is accepted
     * @throws ApproovError.pinningError if the pins cannot be read
     */
    static func hasApproovPinMatch(host: String, certChain: [SecCertificate]) throws -> Bool {
        return try hasApproovPinMatch(host: host, certChain: certChain, pins: Approov.getPins("public-key-sha256"))
    }

    /**
     * Checks whether a validated certificate chain contains a match to a pins map. The host is looked up
     * exactly, regardless of case and one trailing dot, on the host and the keys. An IP address is looked up
     * in its canonical form. The "*" key holds the Managed Trust Roots and is never a pattern.
     *
     * - A host that is not a key of the pins map is not pinned, and the connection is accepted.
     * - A host with keys is accepted only if one key matches a certificate of the chain.
     * - A host with no keys uses the Managed Trust Roots. If there are none, the connection is accepted on
     *   OS trust, with one warning for the host.
     *
     * @param host for which to check pinning
     * @param certChain is the certificate path that trust evaluation built
     * @param pins is the pins map from the Approov SDK, or nil if the SDK did not return one
     * @return Bool true if the connection is accepted
     * @throws ApproovError.pinningError if pins is nil
     */
    static func hasApproovPinMatch(host: String, certChain: [SecCertificate], pins: [String: [String]]?) throws -> Bool {
        guard let approovCertHashes = pins else {
            throw ApproovError.pinningError(message: "Approov SDK getPins() call failed")
        }
        let wanted = pinLookupKey(host)
        guard var certHashesBase64 = approovCertHashes.first(where: { $0.key != "*" && pinLookupKey($0.key) == wanted })?.value else {
            ApproovService.log(.debug, "ApproovService: Pin verification \(host) unpinned")
            return true
        }
        if certHashesBase64.isEmpty {
            certHashesBase64 = approovCertHashes["*"] ?? []
            if certHashesBase64.isEmpty {
                // No host pins and no Managed Trust Roots: OS trust, one warning per host and pin set
                warnOfOSTrust(host: wanted, pins: approovCertHashes)
                return true
            }
        }

        // We have one or more cert hashes for the host, compare them against the validated chain
        for cert in certChain {
            if let publicKeyInfo = publicKeyInfoOfCertificate(certificate: cert) {
                // Compute the SHA-256 hash of the public key info
                let publicKeyHash = sha256(data: publicKeyInfo)
                for certHashBase64 in certHashesBase64 {
                    if publicKeyHash == Data(base64Encoded: certHashBase64) {
                        ApproovService.log(.debug, "ApproovService: Matched pin for \(host) from \(certHashesBase64.count) pins")
                        return true
                    }
                }
            } else {
                ApproovService.log(.debug, "ApproovService: Skipping pin checking for unknown certificate type")
            }
        }

        // No match in current set of pins from Approov SDK and the validated certificate chain
        ApproovService.log(.error, "ApproovService: Pinning rejection for \(host)")
        return false
    }

    /**
     * Gets the form of a host that the pins map is looked up with. An IP address is given in its canonical
     * form without brackets. Any other host is lowercase, without scheme, path, port and one trailing dot.
     *
     * @param host is the host or pins map key
     * @return the lookup form of the host
     */
    static func pinLookupKey(_ host: String) -> String {
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var v4 = in_addr()
        if inet_pton(AF_INET, bare, &v4) == 1 {
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &v4, &buffer, socklen_t(buffer.count)) != nil {
                return String(cString: buffer)
            }
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, bare, &v6) == 1 {
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            if inet_ntop(AF_INET6, &v6, &buffer, socklen_t(buffer.count)) != nil {
                return String(cString: buffer)
            }
        }
        return ApproovService.normalisedHost(host)
    }

    /** Lock for the OS trust warning state */
    private static let warningLock = NIOLock()

    /** Pin set for which the warned hosts were recorded */
    private static var warnedPins: [String: [String]] = [:]

    /** Hosts that were warned of OS trust for the current pin set */
    private static var warnedHosts: Set<String> = []

    /**
     * Logs one warning per host while the pin set does not change. The warning names the host, never a pin.
     *
     * @param host is the lookup form of the host
     * @param pins is the current pins map
     */
    private static func warnOfOSTrust(host: String, pins: [String: [String]]) {
        let firstTime = warningLock.withLock { () -> Bool in
            if warnedPins != pins {
                warnedPins = pins
                warnedHosts = []
            }
            return warnedHosts.insert(host).inserted
        }
        if firstTime {
            ApproovService.log(.warning, "ApproovService: \(host) has no pins and no Managed Trust Roots; " +
                "its connections use OS trust only")
        }
    }

    /**
     * Gets a certificate's subject public key info (SPKI).
     *
     * @param certiificate is the SecCertificate being verified
     * @return the public key for the cerrtificate ot nil if there was a problem
     */
    static func publicKeyInfoOfCertificate(certificate: SecCertificate) -> Data? {
        // get the public key of the certificate
        guard let publicKey = SecCertificateCopyKey(certificate) else {
            return nil
        }

        // get the SPKI header depending on the public key's type and size
        guard var spkiHeader = publicKeyInfoHeaderForKey(publicKey: publicKey) else {
            return nil
        }
        
        // combine the public key header and the public key data to form the public key info
        guard let publicKeyData = SecKeyCopyExternalRepresentation(publicKey, nil) else {
            return nil
        }
        spkiHeader.append(publicKeyData as Data)
        return spkiHeader
    }

    /**
     * Gets the subject public key info (SPKI) header depending on a public key's type and size.
     *
     * @param publicKey is the public key whose SPKI header is being obtained
     * @return SPKI header data or nil if there was a problem
     */
    static func publicKeyInfoHeaderForKey(publicKey: SecKey) -> Data? {
        guard let publicKeyAttributes = SecKeyCopyAttributes(publicKey) else {
            return nil
        }
        if let keyType = (publicKeyAttributes as NSDictionary).value(forKey: kSecAttrKeyType as String) {
            if let keyLength = (publicKeyAttributes as NSDictionary).value(forKey: kSecAttrKeySizeInBits as String) {
                // Find the SPKI header
                if let spkiHeader:Data = ApproovPinningVerifier.spkiHeaders[keyType as! String]?[keyLength as! Int] {
                    return spkiHeader
                }
            }
        }
        return nil
    }

    /**
     * SHA256 of given input bytes.
     *
     * @param data to be hashed
     * @return the SHA256 of the data
     */
    static func sha256(data: Data) -> Data {
        var hash = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes {
            _ = CC_SHA256($0.baseAddress, CC_LONG(data.count), &hash)
        }
        return Data(hash)
    }
}

/** Reads the certificate chain of an evaluated trust on OS versions without SecTrustCopyCertificateChain */
private protocol LegacyCertificateChainReading {
    static func certificateChain(of trust: SecTrust) -> [SecCertificate]?
}

private enum LegacyCertificateChain: LegacyCertificateChainReading {
    @available(iOS, deprecated: 15.0)
    @available(macOS, deprecated: 12.0)
    @available(tvOS, deprecated: 15.0)
    @available(watchOS, deprecated: 8.0)
    static func certificateChain(of trust: SecTrust) -> [SecCertificate]? {
        let count = SecTrustGetCertificateCount(trust)
        guard count > 0 else {
            return nil
        }
        var chain: [SecCertificate] = []
        for index in 0..<count {
            guard let certificate = SecTrustGetCertificateAtIndex(trust, index) else {
                return nil
            }
            chain.append(certificate)
        }
        return chain
    }
}
