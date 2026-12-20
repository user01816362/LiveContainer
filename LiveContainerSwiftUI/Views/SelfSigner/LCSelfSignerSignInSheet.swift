//
//  LCSelfSignerSignInSheet.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Native interactive Apple Account sign-in sheet with full two-factor authentication flow.
struct LCSelfSignerSignInSheet: View {
    private let signerManager = LCSelfSignerManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var appleID = ""
    @State private var password = ""
    @State private var twoFactorCode = ""
    @State private var isSubmitting = false
    @State private var localError: String?
    @FocusState private var focusedField: Field?

    private enum Field: Hashable { case appleID, password, twoFactorCode }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    if let prompt = signerManager.pendingTwoFactorPrompt {
                        twoFactorContent(for: prompt)
                    } else {
                        credentialsContent
                    }
                }
                .padding()
            }
            .scrollBounceBehavior(.basedOnSize)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(signerManager.pendingTwoFactorPrompt == nil ? "Apple Account" : "Two-Factor Verification")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { cancelAndDismiss() }
                }
            }
            .onAppear {
                if appleID.isEmpty {
                    appleID = signerManager.prefilledSignInAppleID ?? ""
                }
            }
            .onChange(of: signerManager.pendingTwoFactorPrompt) { _, newPrompt in
                twoFactorCode = ""
                switch newPrompt {
                case .trustedDeviceCode, .smsCode, .voiceCode:
                    focusedField = .twoFactorCode
                default:
                    break
                }
            }
            .onDisappear {
                if signerManager.pendingTwoFactorPrompt != nil {
                    signerManager.submitTwoFactorReply(.cancel)
                }
                signerManager.prefilledSignInAppleID = nil
            }
        }
        .tint(.blue)
        .interactiveDismissDisabled(isSubmitting || signerManager.pendingTwoFactorPrompt != nil)
    }

    // MARK: - Credentials Entry

    private var credentialsContent: some View {
        VStack(spacing: 18) {
            VStack(spacing: 8) {
                Image(systemName: "person.crop.circle.badge.checkmark")
                    .font(.system(size: 48))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)

                Text("Sign In with Apple Account")
                    .font(.title3.weight(.semibold))

                Text("Sign LiveContainer, sync your JIT-less certificate, and sideload IPAs directly on-device.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                if let team = signerManager.activeAccount?.selectedTeam {
                    LCStatusPill(
                        text: "Active: \(team.name) (\(team.kind.displayName))",
                        systemImage: "person.2.badge.key",
                        tint: .secondary,
                        font: .caption.weight(.medium),
                        horizontalPadding: 10,
                        verticalPadding: 4
                    )
                }
            }
            .padding(.top, 6)

            VStack(spacing: 0) {
                TextField("Apple Account Email", text: $appleID)
                    .keyboardType(.emailAddress)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.next)
                    .focused($focusedField, equals: .appleID)
                    .onSubmit { focusedField = .password }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 48)

                Divider().padding(.leading, 16)

                SecureField("Password", text: $password)
                    .textContentType(.password)
                    .submitLabel(.go)
                    .focused($focusedField, equals: .password)
                    .onSubmit {
                        if canSubmitCredentials { Task { await performSignIn() } }
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 48)
            }
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            if let localError { errorBanner(localError) }

            Button {
                Task { await performSignIn() }
            } label: {
                HStack(spacing: 8) {
                    if isSubmitting { ProgressView().controlSize(.small) }
                    Text(isSubmitting ? "Signing In…" : "Sign In")
                        .font(.headline)
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .tint(.blue)
            .controlSize(.large)
            .disabled(!canSubmitCredentials)

            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "lock.shield.fill")
                    .font(.subheadline)
                    .foregroundStyle(.green)
                    .accessibilityHidden(true)
                Text("Private & Direct Authentication. Your password is sent only to Apple's servers over TLS and is never saved to disk, Keychain, or logs.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Two-Factor Authentication

    @ViewBuilder
    private func twoFactorContent(for prompt: LCTwoFactorPromptKind) -> some View {
        switch prompt {
        case .chooseMethod(let phones):
            chooseMethodView(phones: phones)
        case .trustedDeviceCode(let errorMessage):
            codeEntryView(
                title: "Enter Verification Code",
                subtitle: "A 6-digit code was sent to your trusted Apple devices.",
                errorMessage: errorMessage,
                phones: [],
                resendAction: { signerManager.submitTwoFactorReply(.useTrustedDevice) }
            )
        case .smsCode(let phones, let activePhoneID, let errorMessage):
            let number = phones.first(where: { $0.id == activePhoneID })?.number ?? "your trusted phone"
            codeEntryView(
                title: "Enter SMS Code",
                subtitle: "Enter the 6-digit code sent via text message to \(number).",
                errorMessage: errorMessage,
                phones: phones,
                resendAction: { signerManager.submitTwoFactorReply(.useSMS(phoneID: activePhoneID)) }
            )
        case .voiceCode(let phones, let activePhoneID, let errorMessage):
            let number = phones.first(where: { $0.id == activePhoneID })?.number ?? "your trusted phone"
            codeEntryView(
                title: "Enter Voice Call Code",
                subtitle: "Enter the 6-digit code delivered by phone call to \(number).",
                errorMessage: errorMessage,
                phones: phones,
                resendAction: { signerManager.submitTwoFactorReply(.useVoice(phoneID: activePhoneID)) }
            )
        }
    }

    private func chooseMethodView(phones: [LCTwoFactorPhoneOption]) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.iphone")
                .font(.system(size: 42))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)

            Text("Choose Verification Method")
                .font(.title3.weight(.semibold))

            GlassEffectContainer(spacing: 10) {
                VStack(spacing: 10) {
                    Button {
                        signerManager.submitTwoFactorReply(.useTrustedDevice)
                    } label: {
                        Label("Trusted Apple Device", systemImage: "iphone.radiowaves.left.and.right")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(.blue)
                    .controlSize(.large)

                    ForEach(phones) { phone in
                        Button {
                            signerManager.submitTwoFactorReply(.useSMS(phoneID: phone.id))
                        } label: {
                            Label("SMS — \(phone.number)", systemImage: "message.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glass)
                        .controlSize(.large)

                        Button {
                            signerManager.submitTwoFactorReply(.useVoice(phoneID: phone.id))
                        } label: {
                            Label("Voice Call — \(phone.number)", systemImage: "phone.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glass)
                        .controlSize(.large)
                    }
                }
            }
        }
    }

    private func codeEntryView(
        title: String,
        subtitle: String,
        errorMessage: String?,
        phones: [LCTwoFactorPhoneOption],
        resendAction: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "key.horizontal.fill")
                .font(.system(size: 42))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)

            Text(title).font(.title3.weight(.semibold))
            Text(subtitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            TextField("000000", text: $twoFactorCode)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .multilineTextAlignment(.center)
                .font(.system(.title, design: .monospaced).weight(.bold))
                .tracking(6)
                .focused($focusedField, equals: .twoFactorCode)
                .onChange(of: twoFactorCode) { _, newValue in
                    let digits = String(newValue.filter(\.isNumber).prefix(6))
                    if digits != newValue { twoFactorCode = digits }
                }
                .padding(.vertical, 12)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            if let errorMessage, !errorMessage.isEmpty { errorBanner(errorMessage) }

            Button {
                guard twoFactorCode.count == 6 else { return }
                signerManager.submitTwoFactorReply(.code(twoFactorCode))
            } label: {
                Text("Verify Code")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .tint(.blue)
            .controlSize(.large)
            .disabled(twoFactorCode.count != 6)

            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 10) {
                    Button("Resend Code") {
                        twoFactorCode = ""
                        resendAction()
                    }
                    .buttonStyle(.glass)
                    .controlSize(.regular)

                    if !phones.isEmpty {
                        Menu("Switch Method") {
                            Button("Trusted Apple Device") {
                                signerManager.submitTwoFactorReply(.useTrustedDevice)
                            }
                            ForEach(phones) { phone in
                                Button("SMS to \(phone.number)") {
                                    signerManager.submitTwoFactorReply(.useSMS(phoneID: phone.id))
                                }
                                Button("Voice Call to \(phone.number)") {
                                    signerManager.submitTwoFactorReply(.useVoice(phoneID: phone.id))
                                }
                            }
                        }
                        .buttonStyle(.glass)
                        .controlSize(.regular)
                    }
                }
            }
            .font(.subheadline)
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .accessibilityHidden(true)
            Text(message).font(.footnote)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Actions

    private var canSubmitCredentials: Bool {
        !isSubmitting && !appleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !password.isEmpty
    }

    private func performSignIn() async {
        let email = appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !email.isEmpty, !password.isEmpty else { return }
        localError = nil
        isSubmitting = true
        defer { isSubmitting = false }

        do {
            try await signerManager.signIn(appleID: email, password: password)
            password = ""
            dismiss()
        } catch is CancellationError {
            return
        } catch {
            if case LCSelfSignerError.authenticationCancelled = error {
                localError = nil
            } else {
                localError = error.localizedDescription
            }
        }
    }

    private func cancelAndDismiss() {
        if signerManager.pendingTwoFactorPrompt != nil {
            signerManager.submitTwoFactorReply(.cancel)
        }
        password = ""
        dismiss()
    }
}
