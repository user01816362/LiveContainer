import SwiftUI

struct LCStoreTestFlightSection: View {
    @ObservedObject var model: LCStoreTestFlightController
    @State private var email = ""
    @State private var password = ""
    @State private var code = ""

    var body: some View {
        Section {
            if model.awaitingCode {
                TextField("lc.store.beta.code".loc, text: $code)
                    .textContentType(.oneTimeCode)
                    .keyboardType(.numberPad)
                Button("lc.store.beta.verify".loc) {
                    model.submit(code)
                    code = ""
                }.disabled(code.count != 6 || !code.allSatisfy { $0.isASCII && $0.isNumber })
            } else if let account = model.account {
                Text(account.accountIdentifier)
                Button("lc.store.beta.refresh".loc, systemImage: "arrow.clockwise") {
                    model.refresh()
                }.disabled(model.busy)
                Button("lc.store.beta.signOut".loc, role: .destructive) {
                    model.signOut()
                }.disabled(model.busy)
            } else if !model.busy {
                TextField("lc.store.beta.apple".loc, text: $email)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textContentType(.username)
                SecureField("lc.store.beta.password".loc, text: $password).textContentType(.password)
                Button("lc.store.beta.login".loc) {
                    model.signIn(email, password: password)
                    password = ""
                }.disabled(email.isEmpty || password.isEmpty)
            }
            if model.busy {
                if !model.awaitingCode { ProgressView() }
                Button("lc.store.cancel".loc, role: .cancel) {
                    code = ""
                    model.cancel()
                }
            }
            if let error = model.error { Text(error).foregroundStyle(.red) }
        } header: {
            Text("lc.store.beta.account".loc)
        } footer: {
            Text("lc.store.beta.hint".loc)
        }
        .onAppear { if model.apps == nil { model.refresh() } }
        .onDisappear {
            password = ""
            code = ""
        }

        if let receipt = model.receipt, FileManager.default.fileExists(atPath: receipt.file.path) {
            Section("lc.store.beta.saved".loc) {
                Text(receipt.app.name)
                Text(receipt.file.lastPathComponent).font(.caption)
                Text("lc.store.beta.path".loc)
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        if let apps = model.apps {
            Section("lc.store.beta.joined".loc) {
                if apps.isEmpty { Text("lc.store.beta.empty".loc) }
                ForEach(apps) { app in
                    Button {
                        model.refresh(app)
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(app.name)
                                Text(app.bundleIdentifier).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "arrow.down.circle")
                        }
                    }
                    .disabled(model.busy)
                    .accessibilityHint("lc.store.beta.download".loc)
                }
            }
        }
    }
}
