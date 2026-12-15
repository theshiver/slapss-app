//
//  OAuthSecurityHelper.swift
//  slapss
//
//  Shared OAuth 2.0 security primitives for PKCE verifier/challenge generation,
//  cryptographically random `state` nonces, and strict callback URI + state
//  validation. Uses only Apple system frameworks (Foundation, Security, CryptoKit).
//

import CryptoKit
import Foundation
import Security

enum OAuthSecurityHelper {
    enum Error: Swift.Error, LocalizedError, Equatable {
        case randomGenerationFailed(OSStatus)

        var errorDescription: String? {
            switch self {
            case .randomGenerationFailed(let status):
                return "Couldn't generate secure random bytes (OSStatus \(status))."
            }
        }
    }

    /// Generates a cryptographically random, unpadded base64url-encoded string.
    /// Throws `Error.randomGenerationFailed` if `SecRandomCopyBytes` returns
    /// any status other than `errSecSuccess` or if `byteCount <= 0`.
    static func generateRandomBase64URL(
        byteCount: Int = 32,
        randomBytes: (Int, UnsafeMutableRawPointer) -> OSStatus = { count, buffer in
            SecRandomCopyBytes(kSecRandomDefault, count, buffer)
        }
    ) throws -> String {
        guard byteCount > 0 else {
            throw Error.randomGenerationFailed(errSecParam)
        }

        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = bytes.withUnsafeMutableBytes { rawBuffer -> OSStatus in
            guard let baseAddress = rawBuffer.baseAddress else {
                return errSecParam
            }
            return randomBytes(byteCount, baseAddress)
        }

        guard status == errSecSuccess else {
            throw Error.randomGenerationFailed(status)
        }

        return Data(bytes).base64URLEncodedString()
    }

    /// Computes the PKCE S256 code challenge (`BASE64URL(SHA256(ASCII(verifier)))`).
    static func computeCodeChallenge(verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return Data(digest).base64URLEncodedString()
    }

    /// Validates an OAuth redirect callback URL against the registered redirect URI
    /// and the expected `state` nonce:
    /// - Exact case-insensitive `scheme` match (non-empty)
    /// - Exact `host` match (handling both `scheme://host` and `scheme:/path`)
    /// - Exact `port` match
    /// - Exact `path` match
    /// - Single `state` query parameter matching `expectedState` in constant time
    static func isValidCallback(
        _ callbackURL: URL,
        expectedRedirectURI: String,
        expectedState: String
    ) -> Bool {
        guard !expectedState.isEmpty,
              let expectedComponents = URLComponents(string: expectedRedirectURI),
              let expectedScheme = expectedComponents.scheme, !expectedScheme.isEmpty,
              let callbackComponents = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false),
              let callbackScheme = callbackComponents.scheme else {
            return false
        }

        guard callbackScheme.lowercased() == expectedScheme.lowercased(),
              callbackComponents.host == expectedComponents.host,
              callbackComponents.port == expectedComponents.port,
              callbackComponents.path == expectedComponents.path else {
            return false
        }

        let stateItems = (callbackComponents.queryItems ?? []).filter { $0.name == "state" }
        guard stateItems.count == 1,
              let receivedState = stateItems.first?.value,
              !receivedState.isEmpty else {
            return false
        }

        return constantTimeEquals(receivedState, expectedState)
    }

    /// Constant-time UTF-8 string comparison to prevent timing side-channels
    /// when verifying OAuth `state` nonces.
    static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let lhsBytes = Array(lhs.utf8)
        let rhsBytes = Array(rhs.utf8)
        guard lhsBytes.count == rhsBytes.count else {
            return false
        }

        var diff: UInt8 = 0
        for index in 0..<lhsBytes.count {
            diff |= lhsBytes[index] ^ rhsBytes[index]
        }
        return diff == 0
    }
}

extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
