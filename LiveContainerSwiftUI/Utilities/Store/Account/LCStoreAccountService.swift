import Foundation
import AppleAuth

enum LCStoreAccountService {
    static func signIn(
        accountIdentifier: String,
        password: String,
        verificationCode: @escaping @Sendable () async throws -> String
    ) async throws -> StoreSession {
        let directory = try LCStoreAccountSessionStore.stateDirectory()
        let client = try await StoreClient(directory: directory, protocol: .configurator)
        let session: StoreSession
        do {
            session = try await client.login(
                email: accountIdentifier,
                password: password,
                verification: Verification(code: verificationCode)
            )
            try LCStoreAccountSessionStore.protectStateFiles()
            try await client.close()
        } catch {
            try? LCStoreAccountSessionStore.protectStateFiles()
            try? await client.close()
            throw error
        }
        return session
    }
}
