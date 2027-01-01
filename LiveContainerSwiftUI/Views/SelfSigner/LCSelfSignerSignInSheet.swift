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
    @State private var knownTrustedPhones: [LCTwoFactorPhoneOption] = []
    @State private var twoFactorInFlightMessage: String?
    @State private var isSubmitting = false
    @State private var localError: String?
    @FocusState private var focusedField: Field?

    private enum Field: Hashable { case appleID, password, twoFactorCode }

    private enum ActiveTwoFactorChannel: Equatable {
        case trustedDevice
        case sms(phoneID: String?)
        case voice(phoneID: String?)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    if let prompt = signerManager.pendingTwoFactorPrompt {
                        twoFactorContent(for: prompt)
                    } else if let statusMessage = twoFactorInFlightMessage, isSubmitting {
                        twoFactorProgressView(message: statusMessage)
                    } else {
                        credentialsContent
                    }
                }
                .padding()
            }
            .scrollBounceBehavior(.basedOnSize)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(isInTwoFactorFlow ? "Two-Factor Verification" : "Apple Account")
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
                if let newPrompt {
                    twoFactorInFlightMessage = nil
                    switch newPrompt {
                    case .chooseMethod(let phones):
                        knownTrustedPhones = usablePhoneOptions(phones)
                    case .trustedDeviceCode(_, let phones):
                        if !phones.isEmpty { knownTrustedPhones = usablePhoneOptions(phones) }
                        focusedField = .twoFactorCode
                    case .smsCode(let phones, _, _), .voiceCode(let phones, _, _):
                        if !phones.isEmpty { knownTrustedPhones = usablePhoneOptions(phones) }
                        focusedField = .twoFactorCode
                    }
                }
            }
            .onDisappear {
                if signerManager.pendingTwoFactorPrompt != nil {
                    signerManager.submitTwoFactorReply(.cancel)
                }
                twoFactorInFlightMessage = nil
                knownTrustedPhones = []
                signerManager.prefilledSignInAppleID = nil
            }
        }
        .tint(.blue)
        .interactiveDismissDisabled(isSubmitting || signerManager.pendingTwoFactorPrompt != nil)
    }

    private var isInTwoFactorFlow: Bool {
        signerManager.pendingTwoFactorPrompt != nil || (twoFactorInFlightMessage != nil && isSubmitting)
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
                LCGlassButtonLabel(
                    title: isSubmitting ? "Signing In…" : "Sign In",
                    systemImage: "arrow.right.circle.fill",
                    prominent: true,
                    fillsWidth: true,
                    isBusy: isSubmitting,
                    font: .headline
                )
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
                Text("Your Developer Portal password is saved in this device’s Keychain to renew signing sessions automatically. Apple may still require verification.")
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
            chooseMethodView(phones: usablePhoneOptions(phones))
        case .trustedDeviceCode(let errorMessage, let phones):
            let resolvedPhones = challengePhoneOptions(phones)
            codeEntryView(
                title: "Enter Verification Code",
                subtitle: "A 6-digit code was sent to your trusted Apple devices.",
                errorMessage: errorMessage,
                phones: resolvedPhones,
                currentChannel: .trustedDevice,
                resendAction: {
                    submitTwoFactor(.useTrustedDevice, statusMessage: "Requesting trusted device code…")
                }
            )
        case .smsCode(let phones, let activePhoneID, let errorMessage):
            let resolvedPhones = challengePhoneOptions(phones)
            let activeID = usablePhoneID(activePhoneID)
            let number = activeID.flatMap { phoneNumber(for: $0, in: resolvedPhones) }
            codeEntryView(
                title: "Enter SMS Code",
                subtitle: number.map { "Enter the 6-digit code sent via text message to \($0)." }
                    ?? "Enter the 6-digit code sent via text message.",
                errorMessage: errorMessage,
                phones: resolvedPhones,
                currentChannel: .sms(phoneID: activeID),
                resendAction: activeID.map { id in
                    { submitTwoFactor(.useSMS(phoneID: id), statusMessage: "Resending SMS code…") }
                }
            )
        case .voiceCode(let phones, let activePhoneID, let errorMessage):
            let resolvedPhones = challengePhoneOptions(phones)
            let activeID = usablePhoneID(activePhoneID)
            let number = activeID.flatMap { phoneNumber(for: $0, in: resolvedPhones) }
            codeEntryView(
                title: "Enter Voice Call Code",
                subtitle: number.map { "Enter the 6-digit code delivered by phone call to \($0)." }
                    ?? "Enter the 6-digit code delivered by phone call.",
                errorMessage: errorMessage,
                phones: resolvedPhones,
                currentChannel: .voice(phoneID: activeID),
                resendAction: activeID.map { id in
                    { submitTwoFactor(.useVoice(phoneID: id), statusMessage: "Requesting voice call code…") }
                }
            )
        }
    }

    private func usablePhoneID(_ rawID: String) -> String? {
        let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        return id.isEmpty ? nil : id
    }

    private func usablePhoneOptions(_ phones: [LCTwoFactorPhoneOption]) -> [LCTwoFactorPhoneOption] {
        var seen = Set<String>()
        return phones.compactMap { phone in
            guard let id = usablePhoneID(phone.id), seen.insert(id).inserted else { return nil }
            return LCTwoFactorPhoneOption(
                id: id,
                number: phone.number.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }

    private func challengePhoneOptions(_ phones: [LCTwoFactorPhoneOption]) -> [LCTwoFactorPhoneOption] {
        let supplied = usablePhoneOptions(phones)
        return supplied.isEmpty ? knownTrustedPhones : supplied
    }

    private func phoneNumber(for id: String, in phones: [LCTwoFactorPhoneOption]) -> String? {
        guard let number = phones.first(where: { $0.id == id })?.number, !number.isEmpty else { return nil }
        return number
    }

    private func twoFactorProgressView(message: String) -> some View {
        VStack(spacing: 16) {
            ProgressView()
                .controlSize(.large)
                .tint(.blue)

            Text(message)
                .font(.headline)
                .multilineTextAlignment(.center)

            Text("Communicating directly with Apple Account servers…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }

    private func chooseMethodView(phones: [LCTwoFactorPhoneOption]) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.iphone")
                .font(.system(size: 42))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)

            Text("Choose Verification Method")
                .font(.title3.weight(.semibold))

            Text("Select where Apple should deliver your 6-digit verification code.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            GlassEffectContainer(spacing: 10) {
                VStack(spacing: 10) {
                    Button {
                        submitTwoFactor(.useTrustedDevice, statusMessage: "Requesting trusted device code…")
                    } label: {
                        LCGlassButtonLabel(
                            title: "Trusted Apple Device",
                            systemImage: "iphone.radiowaves.left.and.right",
                            prominent: true,
                            fillsWidth: true,
                            font: .headline
                        )
                    }
                    .buttonStyle(.glassProminent)
                    .tint(.blue)
                    .controlSize(.large)

                    if phones.isEmpty {
                        Text("Apple did not provide a trusted phone number. Use a trusted Apple device for verification.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    } else {
                        ForEach(phones) { phone in
                            Button {
                                submitTwoFactor(
                                    .useSMS(phoneID: phone.id),
                                    statusMessage: "Sending SMS to \(phone.number)…"
                                )
                            } label: {
                                LCGlassButtonLabel(
                                    title: "SMS — \(phone.number)",
                                    systemImage: "message.fill",
                                    fillsWidth: true,
                                    font: .headline
                                )
                            }
                            .buttonStyle(.glass)
                            .controlSize(.large)

                            Button {
                                submitTwoFactor(
                                    .useVoice(phoneID: phone.id),
                                    statusMessage: "Requesting call to \(phone.number)…"
                                )
                            } label: {
                                LCGlassButtonLabel(
                                    title: "Voice Call — \(phone.number)",
                                    systemImage: "phone.fill",
                                    fillsWidth: true,
                                    font: .headline
                                )
                            }
                            .buttonStyle(.glass)
                            .controlSize(.large)
                        }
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
        currentChannel: ActiveTwoFactorChannel,
        resendAction: (() -> Void)?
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
                submitTwoFactor(.code(twoFactorCode), statusMessage: "Verifying security code…")
            } label: {
                LCGlassButtonLabel(
                    title: "Verify Code",
                    systemImage: "checkmark.shield.fill",
                    prominent: true,
                    fillsWidth: true,
                    font: .headline
                )
            }
            .buttonStyle(.glassProminent)
            .tint(.blue)
            .controlSize(.large)
            .disabled(twoFactorCode.count != 6)

            // Show every delivery option inline, the way Apple's own 2FA sheet
            // does, instead of hiding them behind a menu that can be empty.
            VStack(alignment: .leading, spacing: 8) {
                Text("Didn't get it?")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)

                GlassEffectContainer(spacing: 8) {
                    VStack(spacing: 8) {
                        if let resendAction {
                            Button {
                                twoFactorCode = ""
                                resendAction()
                            } label: {
                                LCGlassButtonLabel(
                                    title: "Send a new code to my devices",
                                    systemImage: "arrow.clockwise",
                                    fillsWidth: true,
                                    font: .subheadline
                                )
                            }
                            .buttonStyle(.glass)
                            .controlSize(.regular)
                        }

                        if currentChannel != .trustedDevice {
                            Button {
                                submitTwoFactor(
                                    .useTrustedDevice,
                                    statusMessage: "Requesting trusted device code…"
                                )
                            } label: {
                                LCGlassButtonLabel(
                                    title: "Send a code to my devices",
                                    systemImage: "iphone.radiowaves.left.and.right",
                                    fillsWidth: true,
                                    font: .subheadline
                                )
                            }
                            .buttonStyle(.glass)
                            .controlSize(.regular)
                        }

                        ForEach(phones) { phone in
                            if currentChannel != .sms(phoneID: phone.id) {
                                Button {
                                    submitTwoFactor(
                                        .useSMS(phoneID: phone.id),
                                        statusMessage: phone.number.isEmpty
                                            ? "Sending SMS verification code…"
                                            : "Sending SMS to \(phone.number)…"
                                    )
                                } label: {
                                    LCGlassButtonLabel(
                                        title: phone.number.isEmpty ? "Text a verification code" : "Text \(phone.number)",
                                        systemImage: "message.fill",
                                        fillsWidth: true,
                                        font: .subheadline
                                    )
                                }
                                .buttonStyle(.glass)
                                .controlSize(.regular)
                            }
                            if currentChannel != .voice(phoneID: phone.id) {
                                Button {
                                    submitTwoFactor(
                                        .useVoice(phoneID: phone.id),
                                        statusMessage: phone.number.isEmpty
                                            ? "Requesting voice call code…"
                                            : "Requesting call to \(phone.number)…"
                                    )
                                } label: {
                                    LCGlassButtonLabel(
                                        title: phone.number.isEmpty ? "Call with a verification code" : "Call \(phone.number)",
                                        systemImage: "phone.fill",
                                        fillsWidth: true,
                                        font: .subheadline
                                    )
                                }
                                .buttonStyle(.glass)
                                .controlSize(.regular)
                            }
                        }
                    }
                }
            }
            .font(.subheadline)
        }
    }

    private func submitTwoFactor(_ reply: LCTwoFactorUserReply, statusMessage: String) {
        focusedField = nil
        twoFactorInFlightMessage = statusMessage
        signerManager.submitTwoFactorReply(reply)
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
        guard !isSubmitting, !email.isEmpty, !password.isEmpty else { return }
        localError = nil
        knownTrustedPhones = []
        twoFactorInFlightMessage = nil
        isSubmitting = true
        defer {
            twoFactorInFlightMessage = nil
            isSubmitting = false
        }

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
        twoFactorInFlightMessage = nil
        if signerManager.pendingTwoFactorPrompt != nil {
            signerManager.submitTwoFactorReply(.cancel)
        }
        password = ""
        dismiss()
    }
}
