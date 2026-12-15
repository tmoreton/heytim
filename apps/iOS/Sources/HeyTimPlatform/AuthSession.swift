import Foundation
import Observation

public enum AuthPhase: Equatable, Sendable {
  case checking, signedOut
  case codeSent(email: String, purpose: CodePurpose)
  case signedIn
}

public enum CodePurpose: String, Codable, Sendable { case signIn, signUp }

public struct PendingInvitation: Codable, Equatable, Sendable {
  public var kind: String
  public var token: String
  public init(kind: String, token: String) {
    self.kind = kind
    self.token = token
  }
}

struct TokenSet: Codable, Sendable {
  var idToken: String
  var accessToken: String
  var refreshToken: String
  var expiresAt: Date
  var protectedSignIn: Bool? = nil
}

protocol AuthTokenStore {
  func save(_ value: TokenSet) throws
  func load() -> TokenSet?
  func delete()
}

private struct PendingCode: Sendable {
  var email: String
  var purpose: CodePurpose
  var session: String?
  var signUpSession: String?
}

private struct CognitoResponse: Decodable {
  struct Result: Decodable {
    var accessToken: String?
    var expiresIn: Int?
    var idToken: String?
    var refreshToken: String?
    enum CodingKeys: String, CodingKey {
      case accessToken = "AccessToken"
      case expiresIn = "ExpiresIn"
      case idToken = "IdToken"
      case refreshToken = "RefreshToken"
    }
  }
  var authenticationResult: Result? = nil
  var challengeName: String? = nil
  var challengeParameters: [String: String]? = nil
  var credentialCreationOptions: PasskeyCreationOptions? = nil
  var session: String? = nil
  enum CodingKeys: String, CodingKey {
    case authenticationResult = "AuthenticationResult"
    case challengeName = "ChallengeName"
    case challengeParameters = "ChallengeParameters"
    case credentialCreationOptions = "CredentialCreationOptions"
    case session = "Session"
  }
}

private struct CognitoErrorBody: Decodable {
  var type: String?
  var message: String?
  enum CodingKeys: String, CodingKey {
    case type = "__type"
    case message
  }
}

public struct CognitoError: LocalizedError, Sendable {
  public var name: String
  public var message: String
  public var errorDescription: String? { message }
}

@MainActor @Observable
public final class AuthSession {
  public private(set) var phase: AuthPhase = .checking
  public var errorMessage: String?
  public private(set) var email = ""
  public var isBusy = false
  public private(set) var lastCodeSentAt: Date?

  @ObservationIgnored private let configuration: AppConfiguration
  @ObservationIgnored private let network: URLSession
  @ObservationIgnored private var tokens: TokenSet?
  @ObservationIgnored private var pending: PendingCode?
  @ObservationIgnored private let tokenStore: any AuthTokenStore
  @ObservationIgnored private var sessionGeneration: UInt = 0

  private static var uiTestingEnabled: Bool {
    #if DEBUG
      ProcessInfo.processInfo.arguments.contains("--ui-testing")
    #else
      false
    #endif
  }

  private static var uiTestingAuthEnabled: Bool {
    #if DEBUG
      ProcessInfo.processInfo.arguments.contains("--ui-testing-auth")
    #else
      false
    #endif
  }

  static var keychainServiceForCurrentProcess: String {
    let process = ProcessInfo.processInfo
    let isRunningTests =
      process.environment["XCTestConfigurationFilePath"] != nil
      || process.environment["XCInjectBundleInto"] != nil
      || NSClassFromString("XCTestCase") != nil
    guard isRunningTests else { return "ai.heytim.app.auth" }
    return "ai.heytim.app.auth.tests.\(process.processIdentifier)"
  }

  public init(configuration: AppConfiguration, network: URLSession = .shared) {
    self.configuration = configuration
    self.network = network
    self.tokenStore = TokenKeychain(service: Self.keychainServiceForCurrentProcess)
  }

  init(configuration: AppConfiguration, network: URLSession, tokenStore: any AuthTokenStore) {
    self.configuration = configuration
    self.network = network
    self.tokenStore = tokenStore
  }

  public var sessionIdentifier: UInt { sessionGeneration }

  public func restore() async {
    if Self.uiTestingAuthEnabled {
      phase = .signedOut
      return
    }
    if Self.uiTestingEnabled {
      phase = .signedIn
      return
    }
    tokens = tokenStore.load()
    if tokens != nil {
      sessionGeneration &+= 1
      do {
        _ = try await idToken()
        phase = .signedIn
        return
      } catch {
        if tokens != nil {
          // Preserve a refreshable session through transient network failures.
          phase = .signedIn
          errorMessage = error.localizedDescription
          return
        }
      }
    }
    phase = .signedOut
  }

  private var protectedSignIn: Bool { configuration.custom.protectedSignIn == true }
  public var passkeysEnabled: Bool { protectedSignIn && configuration.custom.passkeysEnabled == true }

  public func registerPasskey() async throws {
    let generation = sessionGeneration
    guard passkeysEnabled, phase == .signedIn, !isBusy else { throw APIError.invalidResponse }
    isBusy = true
    defer { isBusy = false }
    _ = try await idToken(forSession: generation)
    guard let access = tokens?.accessToken else { throw APIError.sessionExpired }
    let response = try await invoke("StartWebAuthnRegistration", payload: ["AccessToken": access], viaGateway: false)
    guard let options = response.credentialCreationOptions else { throw APIError.invalidResponse }
    let credential = try await PasskeyAuthorization.register(options: options)
    guard generation == sessionGeneration else { throw APIError.sessionExpired }
    _ = try await invoke("CompleteWebAuthnRegistration", payload: [
      "AccessToken": access, "Credential": credential,
    ], viaGateway: false)
  }

  public func begin(email rawEmail: String, invitation: PendingInvitation?, passkey: Bool = false) async {
    guard !isBusy, !passkey || passkeysEnabled else { return }
    let value = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard value.range(of: #"^[^\s@]+@[^\s@]+\.[^\s@]+$"#, options: .regularExpression) != nil else {
      errorMessage = "Enter a valid email address."
      return
    }
    isBusy = true
    errorMessage = nil
    defer { isBusy = false }
    do {
      if passkey {
        let request = try await invoke("InitiateAuth", payload: [
          "AuthFlow": "USER_AUTH",
          "AuthParameters": ["USERNAME": value, "PREFERRED_CHALLENGE": "WEB_AUTHN"],
        ])
        guard request.challengeName == "WEB_AUTHN", let session = request.session,
          let options = request.challengeParameters?["CREDENTIAL_REQUEST_OPTIONS"]
        else { throw APIError.configuration("Passkey unavailable. Try signing in with email.") }
        let credential = try await PasskeyAuthorization.assertCredential(optionsJSON: options)
        let response = try await invoke("RespondToAuthChallenge", payload: [
          "ChallengeName": "WEB_AUTHN", "Session": session,
          "ChallengeResponses": ["USERNAME": value, "CREDENTIAL": credential],
        ])
        try store(response.authenticationResult, preservingRefreshToken: nil)
        phase = .signedIn
        return
      }
      if let invitation {
        do {
          let response = try await invoke(
            "SignUp",
            payload: [
              "ClientId": configuration.auth.userPoolClientId,
              "Username": value,
              "UserAttributes": [["Name": "email", "Value": value]],
              "ClientMetadata": ["inviteKind": invitation.kind, "inviteToken": invitation.token],
            ])
          if protectedSignIn { try acceptChallenge(response, for: value); return }
          email = value
          pending = PendingCode(
            email: value, purpose: .signUp, session: nil, signUpSession: response.session)
          phase = .codeSent(email: value, purpose: .signUp)
          lastCodeSentAt = Date()
          return
        } catch let error as CognitoError where !protectedSignIn && error.name == "UsernameExistsException" {
          // Existing invitees sign in normally.
        } catch let error as CognitoError where error.name == "UserLambdaValidationException" {
          throw CognitoError(
            name: error.name,
            message: "This invitation is no longer valid. Ask a friend for a fresh Hey Tim link.")
        }
      }
      try await beginSignIn(value)
    } catch is CancellationError {
      return
    } catch let error as CognitoError where error.name == "UserNotFoundException" {
      errorMessage =
        "Hey Tim is invite-only right now. Open a link shared by a member to create your account."
    } catch let error as CognitoError where !protectedSignIn && error.name == "UserNotConfirmedException" {
      do {
        _ = try await invoke(
          "ResendConfirmationCode",
          payload: ["ClientId": configuration.auth.userPoolClientId, "Username": value])
        email = value
        pending = PendingCode(email: value, purpose: .signUp, session: nil, signUpSession: nil)
        phase = .codeSent(email: value, purpose: .signUp)
        lastCodeSentAt = Date()
      } catch { errorMessage = error.localizedDescription }
    } catch { errorMessage = error.localizedDescription }
  }

  public func confirm(code: String) async {
    guard let pending, !isBusy else { return }
    let normalized = code.filter(\.isNumber)
    let required = pending.purpose == .signIn ? 8 : 6
    guard normalized.count == required else {
      errorMessage = "Enter the \(required)-digit code from your email."
      return
    }
    isBusy = true
    errorMessage = nil
    defer { isBusy = false }
    do {
      if pending.purpose == .signIn {
        let response = try await invoke(
          "RespondToAuthChallenge",
          payload: [
            "ChallengeName": "EMAIL_OTP", "ClientId": configuration.auth.userPoolClientId,
            "Session": pending.session ?? "",
            "ChallengeResponses": ["USERNAME": pending.email, "EMAIL_OTP_CODE": normalized],
          ])
        try store(response.authenticationResult, preservingRefreshToken: nil)
      } else {
        var confirmationPayload: [String: Any] = [
          "ClientId": configuration.auth.userPoolClientId,
          "Username": pending.email, "ConfirmationCode": normalized,
        ]
        if let signUpSession = pending.signUpSession {
          confirmationPayload["Session"] = signUpSession
        }
        do {
          let confirmed = try await invoke("ConfirmSignUp", payload: confirmationPayload)
          if protectedSignIn {
            try store(confirmed.authenticationResult, preservingRefreshToken: nil)
            self.pending = nil
            phase = .signedIn
            return
          }
          var authPayload: [String: Any] = [
            "AuthFlow": "USER_AUTH", "ClientId": configuration.auth.userPoolClientId,
            "AuthParameters": ["USERNAME": pending.email],
          ]
          if let confirmedSession = confirmed.session {
            authPayload["Session"] = confirmedSession
          }
          let response = try await invoke("InitiateAuth", payload: authPayload)
          if response.authenticationResult != nil {
            try store(response.authenticationResult, preservingRefreshToken: nil)
          } else {
            throw CognitoError(
              name: "AutoSignInUnavailable",
              message: "Your email is confirmed. Request a new code to sign in.")
          }
        } catch let error as CognitoError where error.name == "CodeMismatchException"
          || error.name == "TooManyRequestsException" {
          throw error
        } catch {
          self.pending = nil
          phase = .signedOut
          throw error
        }
      }
      self.pending = nil
      phase = .signedIn
    } catch { errorMessage = error.localizedDescription }
  }

  public func resendCode() async {
    guard let pending, !isBusy else { return }
    guard lastCodeSentAt.map({ Date().timeIntervalSince($0) >= 30 }) ?? true else { return }
    isBusy = true
    errorMessage = nil
    defer { isBusy = false }
    do {
      if pending.purpose == .signIn {
        try await beginSignIn(pending.email)
      } else {
        let response = try await invoke(
          "ResendConfirmationCode",
          payload: ["ClientId": configuration.auth.userPoolClientId,
                    "Username": pending.email])
        if protectedSignIn { try acceptChallenge(response, for: pending.email); return }
        self.pending = PendingCode(
          email: pending.email, purpose: .signUp, session: nil, signUpSession: nil)
        lastCodeSentAt = Date()
      }
    } catch { errorMessage = error.localizedDescription }
  }

  public func useDifferentEmail() {
    pending = nil
    lastCodeSentAt = nil
    email = ""
    errorMessage = nil
    phase = .signedOut
  }

  public func signOut() async {
    let refreshToken = tokens?.refreshToken
    let useGateway = tokens?.protectedSignIn == true
    // End the local session before suspending for best-effort revocation. A
    // delayed sign-out must never resume later and clear a replacement login.
    clearStoredSession()
    errorMessage = nil
    phase = .signedOut
    if let refreshToken {
      _ = try? await invoke(
        "RevokeToken",
        payload: [
          "ClientId": configuration.auth.userPoolClientId,
          "Token": refreshToken,
        ], viaGateway: useGateway)
    }
  }

  public func expire(ifUsing rejectedToken: String, session: UInt) {
    guard sessionGeneration == session, tokens?.idToken == rejectedToken else { return }
    expireCurrentSession()
  }

  public func idToken(forSession expectedSession: UInt? = nil) async throws -> String? {
    if let expectedSession, expectedSession != sessionGeneration {
      throw APIError.sessionExpired
    }
    if Self.uiTestingEnabled { return "ui-test-token" }
    guard var current = tokens else { return nil }
    if current.expiresAt.timeIntervalSinceNow > 60 { return current.idToken }
    let requestedSession = sessionGeneration
    let response: CognitoResponse
    do {
      if current.protectedSignIn == true {
        response = try await invoke("GetTokensFromRefreshToken",
          payload: ["RefreshToken": current.refreshToken], viaGateway: true)
      } else {
        response = try await invoke(
          "InitiateAuth",
          payload: [
            "AuthFlow": "REFRESH_TOKEN_AUTH", "ClientId": configuration.auth.userPoolClientId,
            "AuthParameters": ["REFRESH_TOKEN": current.refreshToken],
          ], viaGateway: false)
      }
    } catch let error as CognitoError where Self.isTerminalSessionError(error) {
      if sessionMatches(requestedSession, refreshToken: current.refreshToken) {
        expireCurrentSession()
      }
      throw APIError.sessionExpired
    }
    guard sessionMatches(requestedSession, refreshToken: current.refreshToken) else {
      throw APIError.sessionExpired
    }
    do {
      try store(response.authenticationResult, preservingRefreshToken: current.refreshToken)
    } catch let error as CognitoError where error.name == "InvalidTokenResponse" {
      if sessionMatches(requestedSession, refreshToken: current.refreshToken) {
        expireCurrentSession()
      }
      throw APIError.sessionExpired
    }
    current = tokens!
    return current.idToken
  }

  private func expireCurrentSession() {
    clearStoredSession()
    errorMessage = APIError.sessionExpired.localizedDescription
    phase = .signedOut
  }

  private func beginSignIn(_ email: String) async throws {
    let response = try await invoke(
      "InitiateAuth",
      payload: [
        "AuthFlow": "USER_AUTH", "ClientId": configuration.auth.userPoolClientId,
        "AuthParameters": ["USERNAME": email, "PREFERRED_CHALLENGE": "EMAIL_OTP"],
      ])
    if response.authenticationResult != nil {
      try store(response.authenticationResult, preservingRefreshToken: nil)
      phase = .signedIn
      return
    }
    try acceptChallenge(response, for: email)
  }

  private func acceptChallenge(_ response: CognitoResponse, for email: String) throws {
    guard let session = response.session, !session.isEmpty,
      response.challengeName == "EMAIL_OTP" || (protectedSignIn && response.challengeName == "SIGN_UP")
    else {
      throw CognitoError(
        name: "ChallengeUnavailable",
        message: "Email code sign-in is not available for this account.")
    }
    self.email = email
    let purpose: CodePurpose = response.challengeName == "SIGN_UP" ? .signUp : .signIn
    pending = PendingCode(email: email, purpose: purpose,
      session: purpose == .signIn ? session : nil, signUpSession: purpose == .signUp ? session : nil)
    phase = .codeSent(email: email, purpose: purpose)
    lastCodeSentAt = Date()
  }

  private func store(_ result: CognitoResponse.Result?, preservingRefreshToken: String?) throws {
    guard let result, let id = result.idToken, let access = result.accessToken,
      let refresh = result.refreshToken ?? preservingRefreshToken
    else {
      throw CognitoError(
        name: "InvalidTokenResponse", message: "The sign-in service returned an incomplete session."
      )
    }
    let value = TokenSet(
      idToken: id, accessToken: access, refreshToken: refresh,
      expiresAt: Date().addingTimeInterval(TimeInterval(result.expiresIn ?? 3600)),
      protectedSignIn: preservingRefreshToken == nil ? protectedSignIn : tokens?.protectedSignIn)
    try tokenStore.save(value)
    tokens = value
    if preservingRefreshToken == nil { sessionGeneration &+= 1 }
  }

  private func clearStoredSession() {
    sessionGeneration &+= 1
    tokens = nil
    pending = nil
    tokenStore.delete()
  }

  private func sessionMatches(_ generation: UInt, refreshToken: String) -> Bool {
    sessionGeneration == generation && tokens?.refreshToken == refreshToken
  }

  private static func isTerminalSessionError(_ error: CognitoError) -> Bool {
    [
      "NotAuthorizedException", "PasswordResetRequiredException", "UserNotConfirmedException",
      "UserNotFoundException",
    ].contains(error.name)
  }

  private func invoke(_ operation: String, payload: [String: Any], viaGateway: Bool? = nil)
    async throws -> CognitoResponse
  {
    let useGateway = viaGateway ?? protectedSignIn
    let endpoint = useGateway
      ? configuration.custom.apiUrl + "/public/auth/" + operation
      : "https://cognito-idp.\(configuration.auth.awsRegion).amazonaws.com/"
    guard let url = URL(string: endpoint), url.scheme == "https", url.host != nil else {
      throw APIError.configuration("The sign-in region is invalid.")
    }
    var request = URLRequest(url: url, timeoutInterval: 30)
    request.httpMethod = "POST"
    var parameters = payload
    if useGateway {
      parameters.removeValue(forKey: "ClientId")
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    } else {
      request.setValue("application/x-amz-json-1.1", forHTTPHeaderField: "Content-Type")
      request.setValue(
        "AWSCognitoIdentityProviderService.\(operation)", forHTTPHeaderField: "X-Amz-Target")
    }
    request.httpBody = try JSONSerialization.data(withJSONObject: parameters)
    let (data, response) = try await network.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
    if !(200..<300).contains(http.statusCode) {
      let body = try? JSONDecoder().decode(CognitoErrorBody.self, from: data)
      let name =
        (body?.type ?? "CognitoError").split(separator: "#").last.map(String.init) ?? "CognitoError"
      if http.statusCode == 429 || name == "ForbiddenException" {
        throw CognitoError(name: "TooManyRequestsException",
          message: "Too many attempts. Wait a few minutes before trying again.")
      }
      throw CognitoError(name: name, message: body?.message ?? "Sign in could not be completed.")
    }
    if data.isEmpty { return CognitoResponse() }
    return try JSONDecoder().decode(CognitoResponse.self, from: data)
  }
}
