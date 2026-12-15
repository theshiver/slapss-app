//
//  OAuthSecurityHelperTests.swift
//  slapssTests
//

import Foundation
import Security
import XCTest
@testable import slapss

@MainActor
final class OAuthSecurityHelperTests: XCTestCase {
    // MARK: - Random byte generation & PKCE

    func testGenerateRandomBase64URLProducesValidUnpaddedString() throws {
        let first = try OAuthSecurityHelper.generateRandomBase64URL(byteCount: 32)
        let second = try OAuthSecurityHelper.generateRandomBase64URL(byteCount: 32)

        XCTAssertEqual(first.count, 43)
        XCTAssertEqual(second.count, 43)
        XCTAssertNotEqual(first, second)

        for value in [first, second] {
            XCTAssertFalse(value.contains("+"))
            XCTAssertFalse(value.contains("/"))
            XCTAssertFalse(value.contains("="))
        }
    }

    func testGenerateRandomBase64URLUsesURLSafeAlphabetWithoutPadding() throws {
        let encoded = try OAuthSecurityHelper.generateRandomBase64URL(byteCount: 4) { count, buffer in
            let sample: [UInt8] = [0xFB, 0xFF, 0xFE, 0x00]
            sample.withUnsafeBytes { src in
                if let baseAddress = src.baseAddress {
                    buffer.copyMemory(from: baseAddress, byteCount: count)
                }
            }
            return errSecSuccess
        }

        // Standard base64 for [0xFB, 0xFF, 0xFE, 0x00] is "+//+AA==".
        XCTAssertEqual(encoded, "-__-AA")
    }

    func testGenerateRandomBase64URLThrowsOnNonSuccessOSStatus() {
        XCTAssertThrowsError(
            try OAuthSecurityHelper.generateRandomBase64URL(byteCount: 32) { _, _ in
                errSecAllocate
            }
        ) { error in
            XCTAssertEqual(error as? OAuthSecurityHelper.Error, .randomGenerationFailed(errSecAllocate))
        }

        XCTAssertThrowsError(
            try OAuthSecurityHelper.generateRandomBase64URL(byteCount: 32) { _, _ in
                errSecParam
            }
        ) { error in
            XCTAssertEqual(error as? OAuthSecurityHelper.Error, .randomGenerationFailed(errSecParam))
        }
    }

    func testGenerateRandomBase64URLThrowsOnNonPositiveByteCount() {
        XCTAssertThrowsError(
            try OAuthSecurityHelper.generateRandomBase64URL(byteCount: 0)
        ) { error in
            XCTAssertEqual(error as? OAuthSecurityHelper.Error, .randomGenerationFailed(errSecParam))
        }
    }

    func testComputeCodeChallengeMatchesRFC7636Vector() {
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        let expected = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        XCTAssertEqual(OAuthSecurityHelper.computeCodeChallenge(verifier: verifier), expected)
    }

    func testConstantTimeEquals() {
        XCTAssertTrue(OAuthSecurityHelper.constantTimeEquals("abc-123_XYZ", "abc-123_XYZ"))
        XCTAssertFalse(OAuthSecurityHelper.constantTimeEquals("abc-123_XYZ", "abc-123_XYz"))
        XCTAssertFalse(OAuthSecurityHelper.constantTimeEquals("abc-123_XYZ", "abc-123"))
        XCTAssertTrue(OAuthSecurityHelper.constantTimeEquals("", ""))
    }

    // MARK: - Callback validation (MSAL & Google)

    func testValidMSALCallbackAccepted() throws {
        let state = "valid-msal-state-nonce"
        let exact = try XCTUnwrap(URL(string: "\(MSALConfig.redirectURI)?code=abc123&state=\(state)"))
        let uppercaseScheme = try XCTUnwrap(URL(string: "MSAUTH.COM.CANCETIN.SLAPSS://auth?code=abc123&state=\(state)"))

        XCTAssertTrue(
            OAuthSecurityHelper.isValidCallback(
                exact,
                expectedRedirectURI: MSALConfig.redirectURI,
                expectedState: state
            )
        )
        XCTAssertTrue(
            OAuthSecurityHelper.isValidCallback(
                uppercaseScheme,
                expectedRedirectURI: MSALConfig.redirectURI,
                expectedState: state
            )
        )
    }

    func testValidGoogleCallbackAccepted() throws {
        let state = "valid-google-state-nonce"
        let exact = try XCTUnwrap(URL(string: "\(GoogleOAuthConfig.redirectURI)?code=xyz789&state=\(state)"))
        let uppercaseScheme = try XCTUnwrap(
            URL(string: "\(GoogleOAuthConfig.reversedClientID.uppercased()):/oauth2redirect?code=xyz789&state=\(state)")
        )

        XCTAssertTrue(
            OAuthSecurityHelper.isValidCallback(
                exact,
                expectedRedirectURI: GoogleOAuthConfig.redirectURI,
                expectedState: state
            )
        )
        XCTAssertTrue(
            OAuthSecurityHelper.isValidCallback(
                uppercaseScheme,
                expectedRedirectURI: GoogleOAuthConfig.redirectURI,
                expectedState: state
            )
        )
    }

    func testCallbackRejectedWhenStateMissingMismatchedOrDuplicated() throws {
        let expectedState = "expected-state-value"
        let cases = [
            "\(MSALConfig.redirectURI)?code=abc",
            "\(MSALConfig.redirectURI)?code=abc&state=",
            "\(MSALConfig.redirectURI)?code=abc&state=wrong-state",
            "\(MSALConfig.redirectURI)?code=abc&state=\(expectedState)&state=wrong-state",
            "\(MSALConfig.redirectURI)?code=abc&state=\(expectedState)&state=\(expectedState)",
        ]

        for rawURL in cases {
            let url = try XCTUnwrap(URL(string: rawURL))
            XCTAssertFalse(
                OAuthSecurityHelper.isValidCallback(
                    url,
                    expectedRedirectURI: MSALConfig.redirectURI,
                    expectedState: expectedState
                ),
                "Expected callback to be rejected: \(rawURL)"
            )
        }

        let validURL = try XCTUnwrap(URL(string: "\(MSALConfig.redirectURI)?code=abc&state=\(expectedState)"))
        XCTAssertFalse(
            OAuthSecurityHelper.isValidCallback(
                validURL,
                expectedRedirectURI: MSALConfig.redirectURI,
                expectedState: ""
            )
        )
    }

    func testMSALCallbackRejectedWhenSchemeHostPortOrPathMismatched() throws {
        let state = "expected-state-value"
        let invalidURLs = [
            "other.scheme://auth?code=abc&state=\(state)",
            "msauth.com.cancetin.slapss://evil?code=abc&state=\(state)",
            "msauth.com.cancetin.slapss://auth:8443?code=abc&state=\(state)",
            "msauth.com.cancetin.slapss://auth/extra?code=abc&state=\(state)",
            "msauth.com.cancetin.slapss://auth/?code=abc&state=\(state)",
            "msauth.com.cancetin.slapss:/auth?code=abc&state=\(state)",
        ]

        for rawURL in invalidURLs {
            let url = try XCTUnwrap(URL(string: rawURL))
            XCTAssertFalse(
                OAuthSecurityHelper.isValidCallback(
                    url,
                    expectedRedirectURI: MSALConfig.redirectURI,
                    expectedState: state
                ),
                "Expected MSAL callback to be rejected: \(rawURL)"
            )
        }
    }

    func testGoogleCallbackRejectedWhenSchemeHostOrPathMismatched() throws {
        let state = "expected-state-value"
        let scheme = GoogleOAuthConfig.reversedClientID
        let invalidURLs = [
            "com.evil.app:/oauth2redirect?code=abc&state=\(state)",
            "\(scheme)://evil/oauth2redirect?code=abc&state=\(state)",
            "\(scheme):///oauth2redirect?code=abc&state=\(state)",
            "\(scheme):/other?code=abc&state=\(state)",
            "\(scheme):/oauth2redirect/extra?code=abc&state=\(state)",
        ]

        for rawURL in invalidURLs {
            let url = try XCTUnwrap(URL(string: rawURL))
            XCTAssertFalse(
                OAuthSecurityHelper.isValidCallback(
                    url,
                    expectedRedirectURI: GoogleOAuthConfig.redirectURI,
                    expectedState: state
                ),
                "Expected Google callback to be rejected: \(rawURL)"
            )
        }
    }

    // MARK: - Client integration (authorize URL + callback resolution)

    func testBuildAuthorizeURLIncludesStateForBothClients() throws {
        let state = "nonce-state-12345"
        let challenge = "pkce-challenge-67890"

        let msalURL = MSALClient.buildAuthorizeURL(codeChallenge: challenge, state: state)
        let msalItems = try XCTUnwrap(URLComponents(url: msalURL, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(msalItems.first(where: { $0.name == "state" })?.value, state)
        XCTAssertEqual(msalItems.first(where: { $0.name == "code_challenge" })?.value, challenge)

        let googleURL = GoogleOAuthClient.buildAuthorizeURL(codeChallenge: challenge, state: state)
        let googleItems = try XCTUnwrap(URLComponents(url: googleURL, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(googleItems.first(where: { $0.name == "state" })?.value, state)
        XCTAssertEqual(googleItems.first(where: { $0.name == "code_challenge" })?.value, challenge)
    }

    func testMSALClientRejectsSpoofedCallbackBeforeSurfacingOAuthError() throws {
        let expectedState = "msal-expected-state"

        let spoofedStateURL = try XCTUnwrap(
            URL(string: "\(MSALConfig.redirectURI)?error=access_denied&error_description=Spoofed%20message&state=wrong")
        )
        assertMSALInvalidCallback(spoofedStateURL, expectedState: expectedState)

        let spoofedHostURL = try XCTUnwrap(
            URL(string: "msauth.com.cancetin.slapss://evil?error=access_denied&error_description=Spoofed&state=\(expectedState)")
        )
        assertMSALInvalidCallback(spoofedHostURL, expectedState: expectedState)

        let validCodeURL = try XCTUnwrap(
            URL(string: "\(MSALConfig.redirectURI)?code=msal-code&state=\(expectedState)")
        )
        XCTAssertEqual(
            try MSALClient.resolveAuthorizationCode(from: validCodeURL, expectedState: expectedState),
            "msal-code"
        )

        let validErrorURL = try XCTUnwrap(
            URL(string: "\(MSALConfig.redirectURI)?error=access_denied&error_description=User%20denied&state=\(expectedState)")
        )
        do {
            _ = try MSALClient.resolveAuthorizationCode(from: validErrorURL, expectedState: expectedState)
            XCTFail("Expected tokenExchange error for validated OAuth error callback")
        } catch MSALClient.SignInError.tokenExchange(let message) {
            XCTAssertEqual(message, "access_denied: User denied")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testGoogleClientRejectsSpoofedCallbackBeforeSurfacingOAuthError() throws {
        let expectedState = "google-expected-state"

        let spoofedStateURL = try XCTUnwrap(
            URL(string: "\(GoogleOAuthConfig.redirectURI)?error=access_denied&error_description=Spoofed%20message&state=wrong")
        )
        assertGoogleInvalidCallback(spoofedStateURL, expectedState: expectedState)

        let spoofedPathURL = try XCTUnwrap(
            URL(string: "\(GoogleOAuthConfig.reversedClientID):/wrong?error=access_denied&error_description=Spoofed&state=\(expectedState)")
        )
        assertGoogleInvalidCallback(spoofedPathURL, expectedState: expectedState)

        let validCodeURL = try XCTUnwrap(
            URL(string: "\(GoogleOAuthConfig.redirectURI)?code=google-code&state=\(expectedState)")
        )
        XCTAssertEqual(
            try GoogleOAuthClient.resolveAuthorizationCode(from: validCodeURL, expectedState: expectedState),
            "google-code"
        )

        let validErrorURL = try XCTUnwrap(
            URL(string: "\(GoogleOAuthConfig.redirectURI)?error=access_denied&error_description=User%20denied&state=\(expectedState)")
        )
        do {
            _ = try GoogleOAuthClient.resolveAuthorizationCode(from: validErrorURL, expectedState: expectedState)
            XCTFail("Expected tokenExchange error for validated OAuth error callback")
        } catch GoogleOAuthClient.SignInError.tokenExchange(let message) {
            XCTAssertEqual(message, "access_denied: User denied")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - Helpers

    private func assertMSALInvalidCallback(_ url: URL, expectedState: String, file: StaticString = #filePath, line: UInt = #line) {
        do {
            _ = try MSALClient.resolveAuthorizationCode(from: url, expectedState: expectedState)
            XCTFail("Expected MSALClient.SignInError.invalidCallback", file: file, line: line)
        } catch MSALClient.SignInError.invalidCallback {
            // Expected.
        } catch {
            XCTFail("Expected invalidCallback, got \(error)", file: file, line: line)
        }
    }

    private func assertGoogleInvalidCallback(_ url: URL, expectedState: String, file: StaticString = #filePath, line: UInt = #line) {
        do {
            _ = try GoogleOAuthClient.resolveAuthorizationCode(from: url, expectedState: expectedState)
            XCTFail("Expected GoogleOAuthClient.SignInError.invalidCallback", file: file, line: line)
        } catch GoogleOAuthClient.SignInError.invalidCallback {
            // Expected.
        } catch {
            XCTFail("Expected invalidCallback, got \(error)", file: file, line: line)
        }
    }
}
