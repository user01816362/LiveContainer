//
//  LCJITLessDiagnose.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/12/19.
//
import SwiftUI

struct LCEntitlementView : View {
    @State var isLiveProcess: Bool
    @State var loaded = false
    @State var entitlementReadSuccess = false
    
    @State var teamId : String?
    @State var getTaskAllow = false
    @State var keyChainAccessGroup = false
    @State var correctBundleId : String?
    @State var isBundleIdCorrect = false
    @State var appGroup = false
    
    @State var entitlementContent = "Failed to Load Entitlement."
    
    var body: some View {
        if loaded {
            Form {
                Section {
                    if !isLiveProcess {
                        HStack {
                            Text("lc.jitlessDiag.bundleId".loc)
                            Spacer()
                            Text(Bundle.main.bundleIdentifier ?? "lc.common.unknown".loc)
                                .foregroundStyle(entitlementReadSuccess && teamId != nil ? (isBundleIdCorrect ? .green : .red): .gray)
                                .textSelection(.enabled)
                        }
                    }
                    if entitlementReadSuccess {
                        if !isLiveProcess && !isBundleIdCorrect && teamId != nil {
                            HStack {
                                Text("lc.jitlessDiag.bundleIdExpected".loc)
                                Spacer()
                                Text(correctBundleId ?? "lc.common.unknown".loc)
                                    .foregroundStyle(.gray)
                            }
                        }
                        HStack {
                            Text("lc.jitlessDiag.teamId".loc)
                            Spacer()
                            Text(teamId ?? "lc.common.unknown".loc)
                                .foregroundStyle(.gray)
                        }
                        HStack {
                            Text("get-task-allow")
                            Spacer()
                            Text(getTaskAllow ? "lc.common.yes".loc : "lc.common.no".loc)
                                .foregroundStyle(getTaskAllow ? .green : .red)
                        }
                        HStack {
                            Text("com.apple.security.application-groups \("lc.common.correct".loc)")
                            Spacer()
                            Text(appGroup ? "lc.common.yes".loc : "lc.common.no".loc)
                                .foregroundStyle(appGroup ? .green : .red)
                        }
                        HStack {
                            Text("keychain-access-groups \("lc.common.correct".loc)")
                            Spacer()
                            Text(keyChainAccessGroup ? "lc.common.yes".loc : "lc.common.no".loc)
                                .foregroundStyle(keyChainAccessGroup ? .green : .red)
                        }

                    }
                }

                
                Section {
                    Button {
                        UIPasteboard.general.string = entitlementContent
                    } label: {
                        Text("lc.common.copy".loc)
                    }
                    Text(entitlementContent)
                        .font(.system(.subheadline, design: .monospaced))
                }
            }
            .navigationTitle(isLiveProcess ? "lc.settings.liveProcessEntitlements".loc : "lc.settings.liveContainerEntitlements".loc)
            .navigationBarTitleDisplayMode(.inline)
        } else {
            Text("lc.common.loading".loc)
                .onAppear() {
                    onAppear()
                }
        }
    }
    
    func onAppear() {
        if loaded {
            return
        }
        
        defer {
            loaded = true
        }
        
        let executablePath: String?
        
        if !isLiveProcess {
            executablePath = Bundle.main.executablePath
        } else {
            executablePath = Bundle.main.builtInPlugInsURL?.appendingPathComponent("LiveProcess.appex/LiveProcess").path
            if let executablePath, !FileManager.default.fileExists(atPath: executablePath) {
                entitlementContent = "LiveProcess is not installed."
                return
            }
        }

        guard let entitlementXML = getExecutableEntitlementXML(executablePath) else {
            entitlementContent = "Failed to load entitlement."
            return
        }
        entitlementContent = entitlementXML
        
        var format = PropertyListSerialization.PropertyListFormat.xml
        guard let entitlementDict = try? PropertyListSerialization.propertyList(from: entitlementXML.data(using: .utf8) ?? Data(), format: &format) as? [String : AnyObject] else {
            return
        }
        entitlementReadSuccess = true
        let entitlementTeamId = entitlementDict["com.apple.developer.team-identifier"] as? String
        teamId = entitlementTeamId
        if let entitlementTeamId {
            if let appGroups = entitlementDict["com.apple.security.application-groups"] as? Array<String> {
                if appGroups.count > 0 {
                    appGroup = true
                }
            }
            if let keyChainAccessGroups = entitlementDict["keychain-access-groups"] as? Array<String> {
                let hostGroup = "\(entitlementTeamId).com.kdt.livecontainer.host"
                var notFound = isLiveProcess ? keyChainAccessGroups.contains(hostGroup) : !keyChainAccessGroups.contains(hostGroup)
                if !keyChainAccessGroups.contains("\(entitlementTeamId).com.kdt.livecontainer.shared") {
                    notFound = true
                } else {
                    for i in 1..<SharedModel.keychainAccessGroupCount {
                        if !keyChainAccessGroups.contains("\(entitlementTeamId).com.kdt.livecontainer.shared.\(i)") {
                            notFound = true
                            break
                        }
                    }
                }
                keyChainAccessGroup = !notFound
            }
        }
        if let appIdentifier = entitlementDict["application-identifier"] as? String, appIdentifier.count > 11 {
            let startIndex = appIdentifier.index(appIdentifier.startIndex, offsetBy: 11)
            correctBundleId = String(appIdentifier[startIndex...])
            if let bundleId = Bundle.main.bundleIdentifier {
                isBundleIdCorrect = bundleId == correctBundleId
            }
        }
        
        getTaskAllow = entitlementDict["get-task-allow"] as? Bool ?? false

    }
    
}

struct LCJITLessDiagnoseView : View {
    @State var loaded = false
    @State var appGroupId = "Unknown"
    @State var appGroupIdColor : Color = .gray
    @State var store : Store = .Unknown
    @State var certificateDataFound = false
    @State var certificatePasswordFound = false
    @State var appGroupAccessible = false
    @State var certTeamId : String?
    @State var expectedTeamId : String?
    @State var certLastUpdateDateStr : String? = nil
    @State var certificateStatus : Int = -1
    @State var certificateValidateUntil : String? = nil
    @State var diagnosticReport: LCCertificateDiagnosticReport? = nil
    
    @State var isJITLessTestInProgress = false
    
    @State var errorShow = false
    @State var errorInfo = ""
    @State var successShow = false
    @State var successInfo = ""
    
    @EnvironmentObject private var sharedModel : SharedModel
    
    let storeName = LCUtils.getStoreName()
    
    var body: some View {
        if loaded {
            Form {
                Section {
                    HStack {
                        Text("lc.jitlessDiag.bundleId".loc)
                        Spacer()
                        Text(Bundle.main.bundleIdentifier ?? "lc.common.unknown".loc)
                            .foregroundStyle(.gray)
                            .textSelection(.enabled)
                    }

                    HStack {
                        Text("lc.jitlessDiag.appGroupId".loc)
                        Spacer()
                        Text(appGroupId)
                            .foregroundStyle(appGroupIdColor)
                    }
                    HStack {
                        Text("lc.jitlessDiag.appGroupAccessible".loc)
                        Spacer()
                        Text(appGroupAccessible ? "lc.common.yes".loc : "lc.common.no".loc)
                            .foregroundStyle(appGroupAccessible ? .green : .red)
                    }
                    HStack {
                        Text("lc.jitlessDiag.store".loc)
                        Spacer()
                        if store == .AltStore {
                            Text("AltStore")
                                .foregroundStyle(.gray)
                        } else if store == .SideStore {
                            Text("SideStore")
                                .foregroundStyle(.gray)
                        } else if store == .ADP {
                            Text("lc.common.ADP".loc)
                                .foregroundStyle(.gray)
                        } else if store == .SelfSigner {
                            Text("Self-Signer")
                                .foregroundStyle(.gray)
                        } else {
                            Text("lc.common.unknown".loc)
                                .foregroundStyle(.gray)
                        }
                        
                    }
                    NavigationLink {
                        LCEntitlementView(isLiveProcess: false)
                    } label: {
                        Text("lc.settings.liveContainerEntitlements".loc)
                    }
                    if sharedModel.multiLCStatus == 0 {
                        NavigationLink {
                            LCEntitlementView(isLiveProcess: true)
                        } label: {
                            Text("lc.settings.liveProcessEntitlements".loc)
                        }
                    }
                }
                    
                Section() {
                    HStack {
                        Text("lc.jitlessDiag.certDataFound".loc)
                        Spacer()
                        Text(certificateDataFound ? "lc.common.yes".loc : "lc.common.no".loc)
                            .foregroundStyle(certificateDataFound ? .green : .red)
                        
                    }
                    HStack {
                        Text("lc.jitlessDiag.certPassFound".loc)
                        Spacer()
                        Text(certificatePasswordFound ? "lc.common.yes".loc : "lc.common.no".loc)
                            .foregroundStyle(certificatePasswordFound ? .green : .red)
                    }
                    
                    HStack {
                        Text("lc.jitlessDiag.certLastUpdate".loc)
                        Spacer()
                        if let certLastUpdateDateStr {
                            Text(certLastUpdateDateStr)
                                .foregroundStyle(.green)
                        } else {
                            Text("lc.common.unknown".loc)
                                .foregroundStyle(.red)
                        }
                        
                    }
                    if certificateDataFound && certTeamId != nil && certTeamId != expectedTeamId {
                        HStack {
                            Text("lc.jitlessDiag.expectedTeamId".loc)
                            Spacer()
                            Text(expectedTeamId ?? "lc.common.unknown".loc)
                                .foregroundStyle(.gray)
                        }
                    }
                    if certificateDataFound {
                        HStack {
                            Text("lc.jitlessDiag.certTeamId".loc)
                            Spacer()
                            Text(certTeamId ?? "lc.common.unknown".loc)
                                .foregroundStyle(certTeamId != nil && certTeamId == expectedTeamId ? .green : .red)
                        }
                        HStack {
                            Text("lc.jitlessDiag.certificateStatus".loc)
                            Spacer()
                            Text(certificateStatus == -1 ? "lc.jitlessDiag.checking".loc : getStatusText(status: certificateStatus))
                                .foregroundStyle(certificateStatus == 0 ? .green : .red)
                        }
                        HStack {
                            Text("lc.jitlessDiag.certificateValidateUntil".loc)
                            Spacer()
                            Text(certificateValidateUntil != nil ? certificateValidateUntil! : "lc.common.unknown".loc)
                                .foregroundStyle(certificateStatus == 0 ? .green : .red)
                        }
                    }

                    if let report = diagnosticReport {
                        Section {
                            HStack {
                                Text("Certificate Type")
                                Spacer()
                                Text(report.certificateCommonName.map { "\($0) · \(report.certificateKind.rawValue)" }
                                     ?? report.profileKind.rawValue)
                                    .foregroundStyle(report.getTaskAllow == true ? .green : .red)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.trailing)
                            }
                            HStack {
                                Text("get-task-allow (JIT)")
                                Spacer()
                                Text(report.getTaskAllow == true ? "lc.common.yes".loc : "lc.common.no".loc)
                                    .foregroundStyle(report.getTaskAllow == true ? .green : .red)
                            }
                            HStack {
                                Text("Keychain Groups")
                                Spacer()
                                Text("\(report.presentKeychainGroups)/\(report.requiredKeychainGroups)")
                                    .foregroundStyle(report.keychainSeparationReady ? .green : .orange)
                            }
                            ForEach(report.memoryEntitlements.sorted(by: { $0.key < $1.key }), id: \.key) { key, value in
                                HStack {
                                    Text(key.replacingOccurrences(of: "com.apple.developer.kernel.", with: ""))
                                        .font(.caption)
                                    Spacer()
                                    Text(value ? "lc.common.yes".loc : "lc.common.no".loc)
                                        .font(.caption)
                                        .foregroundStyle(value ? .green : .secondary)
                                }
                            }
                            HStack {
                                Text("Profile App ID")
                                Spacer()
                                Text(report.profileAppID ?? "lc.common.unknown".loc)
                                    .foregroundStyle(report.bundleIDMatchesProfile ? .green : .red)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            HStack {
                                Text("Profile Expires")
                                Spacer()
                                Text(report.profileExpiration.map {
                                    DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short)
                                } ?? "lc.common.unknown".loc)
                                    .foregroundStyle(report.isProfileExpired ? .red : .green)
                            }
                            Text(report.appLimitPolicy)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } header: {
                            Text("Signing Profile Capabilities")
                        } footer: {
                            Text("Apple's profile is an allowlist: entitlements in the app's signature must be authorized by embedded.mobileprovision (TN3125). Guest apps inside LiveContainer inherit the host's entitlements and are not subject to Apple's free 3-app limit.")
                        }

                        if !report.warnings.isEmpty {
                            Section {
                                ForEach(report.warnings, id: \.self) { warning in
                                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                }
                            } header: {
                                Text("Signing Diagnostics")
                            }
                        }
                    }
                }
                                
                Section {
                    Button {
                        testJITLessMode()
                    } label: {
                        Text("lc.settings.testJitLess".loc)
                    }
                    .disabled(isJITLessTestInProgress)
                    
                    Button {
                        getHelp()
                    } label: {
                        // we apply a super cool rainbow effect so people will never miss this button
                        Text("lc.jitlessDiag.getHelp".loc)
                            .bold()
                            .rainbow()
                    }
                }

            }
            .navigationTitle("lc.settings.jitlessDiagnose".loc)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        onAppear()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    
                }
            }
            .alert("lc.common.error".loc, isPresented: $errorShow){
            } message: {
                Text(errorInfo)
            }
            .alert("lc.common.success".loc, isPresented: $successShow){
            } message: {
                Text(successInfo)
            }
            
        } else {
            Text("lc.common.loading".loc)
                .onAppear() {
                    onAppear()
                }
        }

    }
    
    func onAppear() {
        
        let task = SecTaskCreateFromSelf(nil)
        guard let value = SecTaskCopyValueForEntitlement(task, "com.apple.developer.team-identifier" as CFString, nil), let teamId = value.takeRetainedValue() as? String else {
            errorInfo = "Failed to read com.apple.developer.team-identifier"
            errorShow = true
            return
        }
        expectedTeamId = teamId
        
        store = LCUtils.store()
        if let fetchedAppGroupId = LCSharedUtils.appGroupID(), !fetchedAppGroupId.isEmpty, fetchedAppGroupId != "Unknown" {
            appGroupId = fetchedAppGroupId
            if store == .SideStore && UserDefaults.sideStoreExist() {
                if fetchedAppGroupId == "group.com.SideStore.SideStore." + teamId {
                    appGroupIdColor = .green
                } else {
                    appGroupIdColor = .orange
                }
            } else {
                appGroupIdColor = .green
            }
        } else {
            appGroupId = "lc.common.unknown".loc
            appGroupIdColor = store == .SelfSigner ? .gray : .red
        }

        appGroupAccessible = LCSharedUtils.appGroupPath() != nil
        diagnosticReport = LCCertificateDiagnostics.inspectInstalledApp()
        certificateDataFound = LCUtils.certificateData() != nil
        certificatePasswordFound = LCSharedUtils.certificatePassword() != nil
        certLastUpdateDateStr = nil
        let lastUpdateDate: Date? = (LCUtils.appGroupUserDefault.object(forKey: "LCCertificateUpdateDate") as? Date)
            ?? (UserDefaults.standard.object(forKey: "LCCertificateUpdateDate") as? Date)
            ?? {
                let ts = UserDefaults.standard.double(forKey: "LCSelfSignerLastCertSyncAt")
                return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
            }()
        if let lastUpdateDate {
            let formatter1 = DateFormatter()
            formatter1.dateStyle = .short
            formatter1.timeStyle = .medium
            certLastUpdateDateStr = formatter1.string(from: lastUpdateDate)
        }
        if certificateDataFound {
            validateCertificate()
        }

        loaded = true
    }
    
    func testJITLessMode() {
        if !certificateDataFound {
            errorInfo = "lc.settings.error.certNotImported".loc
            errorShow = true
            return
        }

        isJITLessTestInProgress = true
        let currentStore = LCUtils.store()
        let currentStoreName = LCUtils.getStoreName()
        Task { @MainActor in
            let (success, errorMessage): (Bool, String?) = await withCheckedContinuation { continuation in
                LCUtils.validateJITLessSetup { success, error in
                    continuation.resume(returning: (success, error?.localizedDescription))
                }
            }
            if success {
                successInfo = "lc.jitlessSetup.success".loc
                successShow = true
            } else {
                let detailSuffix = (errorMessage?.isEmpty == false) ? "\n\(errorMessage!)" : ""
                if currentStore == .SelfSigner {
                    errorInfo = "The test library failed to load, which indicates a signing certificate issue. Open Self-Signer Account Hub and try: 1. Syncing or regenerating your signing certificate; 2. Refreshing LiveContainer (a full re-sign is required if the certificate changed); 3. Verifying device pairing and the local loopback VPN are active." + detailSuffix
                } else {
                    errorInfo = "lc.jitlessSetup.error.testLibLoadFailed %@ %@ %@".localizeWithFormat(currentStoreName, currentStoreName, currentStoreName) + detailSuffix
                }
                errorShow = true
            }
            isJITLessTestInProgress = false
        }
    }
    
    func getHelp() {
        UIApplication.shared.open(URL(string: "https://livecontainer.github.io/docs/faq/jit-less-mode-setup")!)
    }
    
    func validateCertificate() {
        certificateStatus = -1
        certificateValidateUntil = nil
        certTeamId = nil
        Task { @MainActor in
            let (status, date, ou, error): (Int32, Date?, String?, String?) = await withCheckedContinuation { continuation in
                LCUtils.validateCertificate { status, date, ou, error in
                    continuation.resume(returning: (status, date, ou, error))
                }
            }
            if let error {
                errorInfo = error.loc
                errorShow = true
                certificateStatus = 2
                return
            }
            certificateStatus = Int(status)
            if let date {
                let formatter1 = DateFormatter()
                formatter1.dateStyle = .short
                formatter1.timeStyle = .medium
                certificateValidateUntil = formatter1.string(from: date)
            }
            if let ou {
                certTeamId = ou
            }
        }
    }
    
    func getStatusText(status: Int) -> String {
        switch status {
        case 0:
            return "lc.jitlessDiag.certificateValid".loc
        case 1:
            return "lc.jitlessDiag.certificateRevoked".loc
        default:
            return "lc.common.unknown".loc
        }
    }
}
