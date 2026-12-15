import AuthenticationServices
import Foundation
import XCTest
@testable import HeyTimApple

final class PasskeyAuthorizationTests: XCTestCase {
  private func creationOptions(domain: String = "heytim.ai") throws -> PasskeyCreationOptions {
    let options = """
      {"rp":{"name":"Hey Tim","id":"\(domain)"},"user":{"name":"member@example.com","id":"AAEC"},
       "challenge":"-_8","excludeCredentials":[{"type":"public-key","id":"BAU"}],
       "authenticatorSelection":{"userVerification":"preferred"}}
      """
    return try JSONDecoder().decode(PasskeyCreationOptions.self, from: Data(options.utf8))
  }

  @MainActor func testRegistrationPinsDomainAndRequiresDeviceVerification() throws {
    XCTAssertThrowsError(
      try PasskeyAuthorization.registrationRequest(options: creationOptions(domain: "example.com")))
    if #available(iOS 17.4, macOS 13.5, *) {
      let request = try PasskeyAuthorization.registrationRequest(options: creationOptions())
      XCTAssertEqual(request.relyingPartyIdentifier, "heytim.ai")
      XCTAssertEqual(request.challenge, Data([251, 255]))
      XCTAssertEqual(request.userID, Data([0, 1, 2]))
      XCTAssertEqual(request.userVerificationPreference, .required)
      XCTAssertEqual(request.excludedCredentials?.first?.credentialID, Data([4, 5]))
    } else {
      XCTAssertThrowsError(try PasskeyAuthorization.registrationRequest(options: creationOptions()))
    }
  }

  @MainActor func testAssertionHonorsCognitoCredentialListAndRequiresVerification() throws {
    let options = """
      {"rpId":"heytim.ai","challenge":"AAE","userVerification":"discouraged",
       "allowCredentials":[{"id":"-_8","type":"public-key","transports":["internal","hybrid"]}]}
      """
    let request = try PasskeyAuthorization.assertionRequest(optionsJSON: options)
    XCTAssertEqual(request.relyingPartyIdentifier, "heytim.ai")
    XCTAssertEqual(request.userVerificationPreference, .required)
    XCTAssertEqual(request.challenge, Data([0, 1]))
    XCTAssertEqual(request.allowedCredentials.map(\.credentialID), [Data([251, 255])])
  }

  @MainActor func testMalformedRequestNeverWidensCredentialSelection() {
    for input in [
      #"{"rpId":"heytim.ai.example.com","challenge":"AAE"}"#,
      #"{"rpId":"heytim.ai","challenge":""}"#,
      #"{"rpId":"heytim.ai","challenge":"bad!"}"#,
      #"{"rpId":"heytim.ai","challenge":"AAE","allowCredentials":[{"type":"public-key","id":"!"}]}"#,
      #"{"rpId":"heytim.ai","challenge":"AAE","allowCredentials":[{"type":"unknown","id":"AAE"}]}"#,
    ] {
      XCTAssertThrowsError(try PasskeyAuthorization.assertionRequest(optionsJSON: input))
    }
  }

  func testRegistrationAndAssertionReturnSeparateBase64URLPayloads() throws {
    let registration = PasskeyResult(
      id: Data([251, 255]), clientData: Data([1]), crossPlatform: false,
      response: .registration(attestation: Data([2]))).credential
    XCTAssertEqual(registration["id"] as? String, "-_8")
    XCTAssertEqual(registration["rawId"] as? String, "-_8")
    let attestation = try XCTUnwrap(registration["response"] as? [String: Any])
    XCTAssertEqual(attestation["clientDataJSON"] as? String, "AQ")
    XCTAssertEqual(attestation["attestationObject"] as? String, "Ag")
    XCTAssertEqual(attestation["transports"] as? [String], ["hybrid", "internal"])
    XCTAssertNil(attestation["signature"])

    let assertion = PasskeyResult(
      id: Data([0]), clientData: Data([1]), crossPlatform: true,
      response: .assertion(
        authenticatorData: Data([2]), signature: Data([3]), userHandle: Data([4]))).credential
    XCTAssertEqual(assertion["authenticatorAttachment"] as? String, "cross-platform")
    XCTAssertEqual(assertion["response"] as? [String: String], [
      "clientDataJSON": "AQ", "authenticatorData": "Ag", "signature": "Aw", "userHandle": "BA",
    ])
    XCTAssertTrue(JSONSerialization.isValidJSONObject(assertion))
  }
}
