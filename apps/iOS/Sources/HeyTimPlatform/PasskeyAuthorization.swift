import AuthenticationServices
import Foundation
#if os(iOS)
  import UIKit
#else
  import AppKit
#endif

struct PasskeyCreationOptions: Decodable, Sendable {
  struct RelyingParty: Decodable, Sendable { let id: String }
  struct User: Decodable, Sendable {
    let id: String
    let name: String
    let displayName: String?
  }
  let rp: RelyingParty
  let challenge: String
  let user: User
  let excludeCredentials: [PasskeyDescriptor]?
}

private struct PasskeyAssertionOptions: Decodable {
  let rpId: String
  let challenge: String
  let allowCredentials: [PasskeyDescriptor]?
}

struct PasskeyDescriptor: Decodable, Sendable {
  let id: String
  let type: String

  func descriptor() throws -> ASAuthorizationPlatformPublicKeyCredentialDescriptor {
    guard type == "public-key" else { throw APIError.invalidResponse }
    return try ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: Data(passkey: id))
  }
}

private extension Data {
  init(passkey value: String) throws {
    let standard = value.replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    let padding = String(repeating: "=", count: (4 - standard.utf8.count % 4) % 4)
    guard let bytes = Data(base64Encoded: standard + padding), !bytes.isEmpty,
      bytes.passkeyString == value
    else { throw APIError.invalidResponse }
    self = bytes
  }

  var passkeyString: String {
    base64EncodedString().replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }
}

@MainActor
enum PasskeyAuthorization {
  private static func provider(_ domain: String) throws -> ASAuthorizationPlatformPublicKeyCredentialProvider {
    guard domain == "heytim.ai" else { throw APIError.invalidResponse }
    return ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: domain)
  }

  static func registrationRequest(options: PasskeyCreationOptions) throws
    -> ASAuthorizationPlatformPublicKeyCredentialRegistrationRequest
  {
    let userID = try Data(passkey: options.user.id)
    guard userID.count <= 64, !options.user.name.isEmpty else { throw APIError.invalidResponse }
    let request = try provider(options.rp.id).createCredentialRegistrationRequest(
      challenge: Data(passkey: options.challenge), name: options.user.name, userID: userID)
    request.displayName = options.user.displayName
    request.userVerificationPreference = .required
    let excluded = try (options.excludeCredentials ?? []).map { try $0.descriptor() }
    if #available(iOS 17.4, macOS 13.5, *) {
      request.excludedCredentials = excluded
    } else if !excluded.isEmpty {
      throw APIError.configuration("Update iOS to add another passkey.")
    }
    return request
  }

  static func assertionRequest(optionsJSON: String) throws
    -> ASAuthorizationPlatformPublicKeyCredentialAssertionRequest
  {
    let options = try JSONDecoder().decode(PasskeyAssertionOptions.self, from: Data(optionsJSON.utf8))
    let request = try provider(options.rpId).createCredentialAssertionRequest(
      challenge: Data(passkey: options.challenge))
    request.userVerificationPreference = .required
    request.allowedCredentials = try (options.allowCredentials ?? []).map { try $0.descriptor() }
    return request
  }

  static func register(options: PasskeyCreationOptions) async throws -> [String: Any] {
    let request = try registrationRequest(options: options)
    let result = try await PasskeyPrompt(request: request).perform()
    try Task.checkCancellation()
    guard case .registration = result.response else { throw APIError.invalidResponse }
    return result.credential
  }

  static func assertCredential(optionsJSON: String) async throws -> String {
    let request = try assertionRequest(optionsJSON: optionsJSON)
    let result = try await PasskeyPrompt(request: request).perform()
    try Task.checkCancellation()
    guard case .assertion = result.response else { throw APIError.invalidResponse }
    let data = try JSONSerialization.data(withJSONObject: result.credential)
    return String(decoding: data, as: UTF8.self)
  }
}

// Cognito takes a JSON object for registration and a JSON string for sign-in.
struct PasskeyResult: Sendable {
  enum Response: Sendable {
    case registration(attestation: Data)
    case assertion(authenticatorData: Data, signature: Data, userHandle: Data)
  }

  let id: Data
  let clientData: Data
  let crossPlatform: Bool
  let response: Response

  var credential: [String: Any] {
    var fields: [String: Any] = ["clientDataJSON": clientData.passkeyString]
    switch response {
    case .registration(let attestation):
      fields["attestationObject"] = attestation.passkeyString
      fields["transports"] = ["hybrid", "internal"]
    case .assertion(let authenticatorData, let signature, let userHandle):
      fields["authenticatorData"] = authenticatorData.passkeyString
      fields["signature"] = signature.passkeyString
      fields["userHandle"] = userHandle.passkeyString
    }
    return [
      "type": "public-key", "id": id.passkeyString, "rawId": id.passkeyString,
      "authenticatorAttachment": crossPlatform ? "cross-platform" : "platform",
      "clientExtensionResults": [String: String](), "response": fields,
    ]
  }
}

@MainActor private final class PasskeyPrompt: NSObject, ASAuthorizationControllerDelegate,
  ASAuthorizationControllerPresentationContextProviding
{
  private let window: ASPresentationAnchor
  private var continuation: CheckedContinuation<PasskeyResult, any Error>?
  private let controller: ASAuthorizationController

  init(request: ASAuthorizationRequest) throws {
    #if os(iOS)
      let anchor = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        .first { $0.activationState == .foregroundActive && $0.keyWindow != nil }?.keyWindow
    #else
      let anchor = NSApplication.shared.keyWindow
    #endif
    guard let anchor else { throw APIError.configuration("Open Hey Tim to use a passkey.") }
    window = anchor
    controller = ASAuthorizationController(authorizationRequests: [request])
    super.init()
  }

  func perform() async throws -> PasskeyResult {
    defer { controller.delegate = nil }
    return try await withTaskCancellationHandler {
      try Task.checkCancellation()
      return try await withCheckedThrowingContinuation { continuation in
        self.continuation = continuation
        controller.presentationContextProvider = self
        controller.delegate = self
        controller.performRequests()
      }
    } onCancel: {
      Task { @MainActor in
        self.controller.cancel()
        self.finish(.failure(CancellationError()))
      }
    }
  }

  func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor { window }

  func authorizationController(
    controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization
  ) {
    if let key = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialRegistration,
      let attestation = key.rawAttestationObject, !attestation.isEmpty
    {
      finish(.success(PasskeyResult(
        id: key.credentialID, clientData: key.rawClientDataJSON,
        crossPlatform: key.attachment == .crossPlatform,
        response: .registration(attestation: attestation))))
    } else if let key = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialAssertion {
      finish(.success(PasskeyResult(
        id: key.credentialID, clientData: key.rawClientDataJSON,
        crossPlatform: key.attachment == .crossPlatform,
        response: .assertion(
          authenticatorData: key.rawAuthenticatorData, signature: key.signature, userHandle: key.userID))))
    } else {
      finish(.failure(APIError.invalidResponse))
    }
  }

  func authorizationController(
    controller: ASAuthorizationController, didCompleteWithError error: any Error
  ) {
    let code = (error as? ASAuthorizationError)?.code
    if code == .canceled {
      finish(.failure(CancellationError()))
    } else if #available(iOS 18, macOS 15, *), code == .matchedExcludedCredential {
      finish(.failure(APIError.configuration("A passkey for this account is already saved.")))
    } else {
      finish(.failure(APIError.configuration("Passkey authorization failed. Please try again.")))
    }
  }

  private func finish(_ result: Result<PasskeyResult, any Error>) {
    let pending = continuation
    continuation = nil
    pending?.resume(with: result)
  }
}
