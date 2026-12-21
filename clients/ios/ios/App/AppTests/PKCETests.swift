import XCTest
@testable import App

final class PKCETests: XCTestCase {
    /// RFC 7636 Appendix B known-answer vector.
    func testS256KnownAnswer() {
        XCTAssertEqual(PKCE.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
                       "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    func testVerifierMatchesTheServerFormat() {
        let verifier = PKCE.makeVerifier()
        // Platform.Mobile @verifier_format: [A-Za-z0-9._~-]{43,128}
        XCTAssertNotNil(verifier.range(of: "^[A-Za-z0-9._~-]{43,128}$", options: .regularExpression))
        XCTAssertNotEqual(verifier, PKCE.makeVerifier())
    }

    func testLoginURLCarriesTheChallenge() {
        let url = AuthSession.loginURL(host: "burrow.example.com", challenge: "abc")
        XCTAssertEqual(url.absoluteString, "https://burrow.example.com/auth/login?app_challenge=abc")
    }

    /// The URL the native sheet is opened with: https, the install's host,
    /// /auth/login (which stores the challenge server-side) and exactly one
    /// app_challenge. Opening /auth/sign-in instead skips the challenge.
    func testLoginURLIsTheInstallsAuthLoginWithOneChallenge() throws {
        let url = AuthSession.loginURL(host: "burrow.example.com", challenge: PKCE.challenge(for: PKCE.makeVerifier()))
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "burrow.example.com")
        XCTAssertEqual(components.path, "/auth/login")
        let items = components.queryItems ?? []
        XCTAssertEqual(items.map(\.name), ["app_challenge"])
        XCTAssertEqual(items.first?.value?.count, 43)
    }

    func testCallbackFailuresLogAFixedKindNeverAValue() {
        XCTAssertEqual(AuthSession.Failure.logKind(AuthSession.Failure.exchangeFailed(400)), "exchangeFailed(400)")
        XCTAssertEqual(AuthSession.Failure.logKind(AuthSession.Failure.keychainSaveFailed), "keychainSaveFailed")
        XCTAssertEqual(AuthSession.Failure.logKind(AuthSession.Failure.cancelled), "cancelled")
        XCTAssertEqual(AuthSession.Failure.logKind(NSError(domain: "x", code: 7)), "other(domain=x code=7)")
    }
}
