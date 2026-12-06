#if os(iOS)
import AuthenticationServices
import UIKit
import HappyClawKit

@MainActor
final class PasskeyRegistrationCoordinator: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    private var continuation: CheckedContinuation<HCJSON, any Error>?
    private var controller: ASAuthorizationController?
    func register(options: HCJSON) async throws -> HCJSON {
        guard continuation == nil else { throw PasskeyAuthError.authorizationFailed("通行密钥注册正在进行") }
        guard let challenge = Base64URLCodec.decode(options["challenge"].string), !challenge.isEmpty,
              let user = Base64URLCodec.decode(options["user"]["id"].string), !user.isEmpty else { throw PasskeyAuthError.invalidChallenge }
        let rp = options["rp"]["id"].string
        guard !rp.isEmpty else { throw PasskeyAuthError.invalidRelyingParty }
        let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: rp)
        let request = provider.createCredentialRegistrationRequest(challenge: challenge, name: options["user"]["name"].string, userID: user)
        request.userVerificationPreference = .required
        request.excludedCredentials = options["excludeCredentials"].array.compactMap {
            guard let data = Base64URLCodec.decode($0["id"].string) else { return nil }
            return ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: data)
        }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let controller = ASAuthorizationController(authorizationRequests: [request])
            self.controller = controller; controller.delegate = self; controller.presentationContextProvider = self
            controller.performRequests()
        }
    }
    func cancel() {
        controller?.cancel(); controller = nil
        continuation?.resume(throwing: PasskeyAuthError.cancelled); continuation = nil
    }
    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first { $0.isKeyWindow } ?? ASPresentationAnchor()
    }
    func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        defer { continuation = nil; self.controller = nil }
        guard let credential = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialRegistration,
              let attestation = credential.rawAttestationObject else {
            continuation?.resume(throwing: PasskeyAuthError.authorizationFailed("未收到注册凭据")); return
        }
        let id = Base64URLCodec.encode(credential.credentialID)
        continuation?.resume(returning: .object(["id": .string(id), "rawId": .string(id), "type": .string("public-key"),
            "clientExtensionResults": .object([:]), "response": .object([
                "clientDataJSON": .string(Base64URLCodec.encode(credential.rawClientDataJSON)),
                "attestationObject": .string(Base64URLCodec.encode(attestation)), "transports": .array([.string("internal")])])]))
    }
    func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: any Error) {
        continuation?.resume(throwing: error); continuation = nil; self.controller = nil
    }
}
#endif
