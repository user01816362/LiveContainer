import SwiftUI
import AppleAuth

@MainActor
final class LCStoreAccountController: ObservableObject {
    @Published private(set) var session: LCStoreAccountSession?
    @Published var accountIdentifier = ""
    @Published var password = ""
    @Published var countryCode = ""
    @Published var verificationCode = ""
    @Published private(set) var waitingForCode = false
    @Published private(set) var busy = false
    @Published private(set) var needsStateCleanup = false
    @Published var errorText: String?

    private var codeContinuation: CheckedContinuation<String, Error>?
    private var loginTask: Task<Void, Never>?

    init() {
        refresh()
    }

    func refresh() {
        do {
            session = try LCStoreAccountSessionStore.load()
        } catch {
            session = nil
            errorText = "lc.store.account.error.session".loc
        }
    }

    func signIn() {
        guard !busy else { return }
        let cleanIdentifier = accountIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCountry = countryCode.uppercased()
        guard !cleanIdentifier.isEmpty, cleanIdentifier.count <= 320, !password.isEmpty,
              LCStoreCatalog.countries.contains(cleanCountry) else {
            errorText = "lc.store.account.error.credentials".loc
            return
        }

        busy = true
        errorText = nil
        waitingForCode = false
        verificationCode = ""
        let submittedPassword = password
        loginTask = Task {
            do {
                let native = try await LCStoreAccountService.signIn(
                    accountIdentifier: cleanIdentifier,
                    password: submittedPassword,
                    verificationCode: { [weak self] in
                        guard let self else { throw CancellationError() }
                        return try await self.requestVerificationCode()
                    }
                )
                _ = try native.iosContext(country: cleanCountry.lowercased())
                session = try LCStoreAccountSessionStore.save(
                    native,
                    accountIdentifier: cleanIdentifier,
                    countryCode: cleanCountry
                )
                password = ""
                accountIdentifier = cleanIdentifier
                countryCode = cleanCountry
            } catch is CancellationError {
                password = ""
            } catch {
                password = ""
                errorText = safeError(error, secrets: [submittedPassword, verificationCode, cleanIdentifier])
            }
            if let continuation = codeContinuation {
                codeContinuation = nil
                continuation.resume(throwing: CancellationError())
            }
            waitingForCode = false
            verificationCode = ""
            busy = false
            loginTask = nil
        }
    }

    private func requestVerificationCode() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            guard codeContinuation == nil else {
                continuation.resume(throwing: LCStoreAccountError.invalidSession)
                return
            }
            codeContinuation = continuation
            verificationCode = ""
            waitingForCode = true
        }
    }

    func submitVerificationCode() {
        let code = String(String.UnicodeScalarView(verificationCode.unicodeScalars.filter { (48...57).contains($0.value) }))
        guard code.count == 6, let continuation = codeContinuation else {
            errorText = "lc.store.account.error.code".loc
            return
        }
        codeContinuation = nil
        waitingForCode = false
        verificationCode = ""
        continuation.resume(returning: code)
    }

    func cancelSignIn() {
        loginTask?.cancel()
        if let continuation = codeContinuation {
            codeContinuation = nil
            continuation.resume(throwing: CancellationError())
        }
        waitingForCode = false
        verificationCode = ""
        password = ""
    }

    func signOut() {
        needsStateCleanup = false
        do {
            try LCStoreAccountSessionStore.delete()
            session = nil
            accountIdentifier = ""
            password = ""
            countryCode = ""
            errorText = nil
        } catch {
            do {
                session = try LCStoreAccountSessionStore.load()
            } catch {
                session = nil
            }
            if session == nil {
                accountIdentifier = ""
                password = ""
                countryCode = ""
                needsStateCleanup = true
            }
            errorText = "lc.store.account.error.signOut".loc
        }
    }

    func retryStateCleanup() {
        do {
            try LCStoreAccountSessionStore.delete()
            session = nil
            needsStateCleanup = false
            errorText = nil
        } catch {
            needsStateCleanup = true
            errorText = "lc.store.account.error.signOut".loc
        }
    }

    private func safeError(_ error: Error, secrets: [String]) -> String {
        if let accountError = error as? LCStoreAccountError {
            return accountError.localizationKey.loc
        }
        guard let authError = error as? AppleAuthError else {
            return error.localizedDescription
        }
        var message = authError.localizedDescription
        for secret in secrets where !secret.isEmpty {
            message = message.replacingOccurrences(of: secret, with: "[redacted]", options: .caseInsensitive)
        }
        return message
    }
}

struct LCStoreAccountView: View {
    @ObservedObject var controller: LCStoreAccountController
    @Environment(\.dismiss) private var dismiss
    @State private var choosingCountry = false

    var body: some View {
        NavigationStack {
            Form {
                if let session = controller.session {
                    Section {
                        LabeledContent("lc.store.account.signedIn".loc, value: session.accountIdentifier)
                        LabeledContent("lc.store.account.country".loc) {
                            Text("\(LCStoreRegionPicker.flag(session.requestCountryCode)) \(LCStoreRegionPicker.name(session.requestCountryCode))")
                        }
                        LabeledContent("lc.store.account.storefront".loc, value: session.storefront)
                    } footer: {
                        Text("lc.store.account.separateSession".loc)
                    }
                    Section {
                        Button("lc.store.account.signOut".loc, role: .destructive) {
                            controller.signOut()
                        }
                    }
                } else {
                    if controller.needsStateCleanup {
                        Section {
                            Button("lc.store.account.retryCleanup".loc, systemImage: "arrow.clockwise") {
                                controller.retryStateCleanup()
                            }
                        } footer: {
                            Text("lc.store.account.error.signOut".loc)
                        }
                    }
                    Section {
                        TextField("lc.store.account.identifier".loc, text: $controller.accountIdentifier)
                            .keyboardType(.default)
                            .textContentType(.username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("lc.store.account.password".loc, text: $controller.password)
                            .textContentType(.password)
                        Button {
                            choosingCountry = true
                        } label: {
                            HStack {
                                Text("lc.store.account.country".loc)
                                Spacer()
                                if LCStoreCatalog.countries.contains(controller.countryCode) {
                                    Text("\(LCStoreRegionPicker.flag(controller.countryCode)) \(LCStoreRegionPicker.name(controller.countryCode))")
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text("lc.store.account.chooseCountry".loc)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .accessibilityHint("lc.store.account.countryHint".loc)
                    } header: {
                        Text("lc.store.account.signIn".loc)
                    } footer: {
                        Text("lc.store.account.signInFooter".loc)
                    }

                    if controller.waitingForCode {
                        Section {
                            TextField("lc.store.account.code".loc, text: $controller.verificationCode)
                                .keyboardType(.numberPad)
                                .textContentType(.oneTimeCode)
                            Button("lc.store.account.verify".loc) {
                                controller.submitVerificationCode()
                            }
                            .disabled(controller.verificationCode.unicodeScalars.filter { (48...57).contains($0.value) }.count != 6)
                        } header: {
                            Text("lc.store.account.verification".loc)
                        } footer: {
                            Text("lc.store.account.verificationFooter".loc)
                        }
                    }

                    Section {
                        Button("lc.store.account.signIn".loc, systemImage: "person.crop.circle.badge.checkmark") {
                            controller.signIn()
                        }
                        .disabled(controller.busy || controller.waitingForCode || controller.password.isEmpty)
                        if controller.busy {
                            Button("lc.store.cancel".loc, role: .cancel) { controller.cancelSignIn() }
                        }
                    }
                }

                Section("lc.store.account.legalHeader".loc) {
                    NavigationLink("lc.store.account.openSourceLicenses".loc) {
                        LCStoreLicenseNoticesView()
                    }
                }

                if let error = controller.errorText {
                    Section { Text(error).foregroundStyle(.red) }
                }
            }
            .navigationTitle("lc.store.account.title".loc)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("lc.store.close".loc) {
                        controller.cancelSignIn()
                        dismiss()
                    }
                }
            }
            .sheet(isPresented: $choosingCountry) {
                LCStoreRegionPicker(country: $controller.countryCode)
            }
            .overlay {
                if controller.busy && !controller.waitingForCode {
                    ProgressView("lc.store.account.signingIn".loc)
                        .padding(20)
                        .background(.regularMaterial, in: .rect(cornerRadius: 16))
                }
            }
            .onDisappear {
                controller.cancelSignIn()
            }
        }
    }
}

private struct LCStoreLicenseNoticesView: View {
    @State private var notices: String?
    @State private var loaded = false

    var body: some View {
        ScrollView {
            if let notices {
                Text(notices)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            } else if loaded {
                Text("lc.store.account.licensesUnavailable".loc)
                    .padding()
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 120)
            }
        }
        .task {
            guard !loaded else { return }
            notices = await Task.detached(priority: .utility) {
                AppleAuthLicenseNotices.bundledText()
            }.value
            loaded = true
        }
        .navigationTitle("lc.store.account.openSourceLicenses".loc)
        .navigationBarTitleDisplayMode(.inline)
    }
}
