#if os(iOS)
import AuthenticationServices
import UIKit
import HappyClawKit

@MainActor
final class PasskeyRegistrationCoordinator: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    private let gate = SingleFlightAuthGate<HCJSON>()
    private var controller: ASAuthorizationController?
    private var activeToken: UUID?

    func register(options: HCJSON) async throws -> HCJSON {
        guard gate.currentToken == nil else {
            throw PasskeyAuthError.authorizationFailed("通行密钥注册正在进行")
        }
        guard let challenge = Base64URLCodec.decode(options["challenge"].string), !challenge.isEmpty,
              let user = Base64URLCodec.decode(options["user"]["id"].string), !user.isEmpty else {
            throw PasskeyAuthError.invalidChallenge
        }
        let rp = options["rp"]["id"].string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rp.isEmpty else {
            throw PasskeyAuthError.invalidRelyingParty
        }
        let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: rp)
        let request = provider.createCredentialRegistrationRequest(
            challenge: challenge,
            name: options["user"]["name"].string,
            userID: user
        )
        request.userVerificationPreference = .required
        request.excludedCredentials = options["excludeCredentials"].array.compactMap {
            guard let data = Base64URLCodec.decode($0["id"].string) else { return nil }
            return ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: data)
        }
        return try await gate.begin { [weak self] token in
            guard let self else { return nil }
            let controller = ASAuthorizationController(authorizationRequests: [request])
            controller.delegate = self
            controller.presentationContextProvider = self
            self.controller = controller
            self.activeToken = token
            controller.performRequests()
            return { [weak self, weak controller] in
                controller?.cancel()
                guard let self, self.activeToken == token else { return }
                self.controller = nil
                self.activeToken = nil
            }
        }
    }

    func cancel() {
        gate.cancelCurrent()
    }

    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        PasskeyAuthCoordinator.resolvePresentationAnchor()
    }

    func authorizationController(
        controller: ASAuthorizationController,
        didCompleteWithAuthorization authorization: ASAuthorization
    ) {
        guard controller === self.controller, let token = activeToken else { return }
        self.controller = nil
        self.activeToken = nil
        guard let credential = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialRegistration,
              let attestation = credential.rawAttestationObject else {
            gate.finish(token: token, result: .failure(PasskeyAuthError.authorizationFailed("未收到注册凭据")))
            return
        }
        let id = Base64URLCodec.encode(credential.credentialID)
        let payload: HCJSON = .object([
            "id": .string(id),
            "rawId": .string(id),
            "type": .string("public-key"),
            "clientExtensionResults": .object([:]),
            "response": .object([
                "clientDataJSON": .string(Base64URLCodec.encode(credential.rawClientDataJSON)),
                "attestationObject": .string(Base64URLCodec.encode(attestation)),
                "transports": .array([.string("internal")]),
            ]),
        ])
        gate.finish(token: token, result: .success(payload))
    }

    func authorizationController(
        controller: ASAuthorizationController,
        didCompleteWithError error: any Error
    ) {
        guard controller === self.controller, let token = activeToken else { return }
        self.controller = nil
        self.activeToken = nil
        gate.finish(token: token, result: .failure(error))
    }
}
#endif
