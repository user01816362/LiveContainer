import Foundation
import Combine
import AppleAuth

@MainActor
final class LCStoreTestFlightController: ObservableObject {
    @Published private(set) var account: LCStoreTestFlightAccount?
    @Published private(set) var apps: [LCStoreTestFlightApp]?
    @Published private(set) var receipt: LCStoreTestFlightDownloadReceipt?
    @Published private(set) var busy = false
    @Published private(set) var awaitingCode = false
    @Published private(set) var error: String?
    private var operation: Task<Void, Never>?
    private var pending: CheckedContinuation<String, Error>?

    init() {
        do { account = try LCStoreTestFlightSessionStore.load() }
        catch { self.error = error.localizedDescription }
    }

    private func run(_ body: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        error = nil
        operation = Task {
            defer { busy = false; operation = nil }
            do {
                try Task.checkCancellation()
                try await body()
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    func cancel() {
        operation?.cancel()
        pending?.resume(throwing: CancellationError())
        pending = nil
        awaitingCode = false
    }

    private func verification() async throws -> String {
        try Task.checkCancellation()
        guard operation?.isCancelled == false else { throw CancellationError() }
        return try await withCheckedThrowingContinuation { continuation in
            pending = continuation
            awaitingCode = true
        }
    }

    func submit(_ code: String) {
        pending?.resume(returning: code)
        pending = nil
        awaitingCode = false
    }

    func signIn(_ email: String, password: String) {
        run { [self] in
            let result = try await LCStoreTestFlightService.signIn(
                accountIdentifier: email, password: password
            ) { [weak self] in
                guard let self else { throw CancellationError() }
                return try await self.verification()
            }
            account = result.account
            try await perform(result.client, account: result.account, app: nil)
        }
    }

    func refresh(_ app: LCStoreTestFlightApp? = nil) {
        guard let account else { return }
        run { [self] in
            let client = try await LCStoreTestFlightService.restore(account)
            try await perform(client, account: account, app: app)
        }
    }

    private func perform(_ client: TestFlightClient, account: LCStoreTestFlightAccount,
                         app: LCStoreTestFlightApp?) async throws {
        defer { Task { try? await client.close() } }
        try Task.checkCancellation()
        if let app {
            receipt = try await LCStoreTestFlightService.download(app, using: client)
        } else {
            apps = nil
            apps = try await LCStoreTestFlightService.catalog(using: client)
        }
        try Task.checkCancellation()
        self.account = try await LCStoreTestFlightService.persist(client, account: account)
    }

    func signOut() {
        guard !busy else { return }
        do {
            try LCStoreTestFlightSessionStore.delete()
            account = nil
            receipt = nil
            apps = nil
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}
