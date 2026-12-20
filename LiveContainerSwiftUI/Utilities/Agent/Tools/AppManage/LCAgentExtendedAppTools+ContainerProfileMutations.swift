//
//  LCAgentExtendedAppTools+ContainerProfileMutations.swift
//  LiveContainerSwiftUI
//
//  Container profile field mutation tables and bool/string/numeric builders
//  for `container_profile_manage`.
//

import Foundation

extension LCAgentExtendedAppTools {
    @MainActor
    private struct ProfileMutation {
        let label: String
        let apply: @MainActor (LCContainer) -> String
    }

    private enum FeatureOverrideOp: Sendable {
        case set(Bool)
        case reset
    }

    @MainActor
    static func profileUpdate(
        args: [String: LCJSONValue],
        app: LCAppModel,
        container: LCContainer
    ) -> LCAgentToolExecutionOutcome {
        let rawJSON = trimmedArg(args, "updates_json")
        guard !rawJSON.isEmpty, let data = rawJSON.data(using: .utf8) else {
            return errorOutcome("update requires a JSON object string in 'updates_json'.")
        }
        let updates: [String: LCJSONValue]
        do {
            updates = try JSONDecoder().decode([String: LCJSONValue].self, from: data)
        } catch {
            return errorOutcome("Invalid updates_json: \(error.localizedDescription)")
        }
        guard !updates.isEmpty else {
            return errorOutcome("updates_json object is empty.")
        }

        var mutations: [ProfileMutation] = []
        var errors: [String] = []
        var proposedRotate = container.rotateSpoofProfileOnLaunch
        var proposedRotateMajors = container.rotateOSMajorVersions
        var proposedTotalStorage = container.spoofStorageTotalCapacity
        var proposedAvailStorage = container.spoofStorageAvailableCapacity
        var hardwareModelUpdated = false
        var variantIdUpdated = false

        for (rawKey, val) in updates.sorted(by: { $0.key < $1.key }) {
            let norm = canonicalKey(rawKey)
            if let mutation = buildProfileBoolMutation(norm: norm, rawKey: rawKey, val: val, errors: &errors) {
                if norm == "rotatespoofprofileonlaunch", let b = val.boolValue { proposedRotate = b }
                mutations.append(mutation)
                continue
            }
            if let mutation = buildProfileStringMutation(norm: norm, rawKey: rawKey, val: val, errors: &errors) {
                if norm == "rotateosmajorversions", let s = val.stringValue { proposedRotateMajors = s }
                if norm == "spoofhardwaremodel" { hardwareModelUpdated = true }
                if norm == "spoofdevicevariantid" { variantIdUpdated = true }
                mutations.append(mutation)
                continue
            }
            if let mutation = buildProfileNumericMutation(norm: norm, rawKey: rawKey, val: val, errors: &errors) {
                if norm == "spoofstoragetotalcapacity", let n = exactInt64(val) { proposedTotalStorage = n }
                if norm == "spoofstorageavailablecapacity", let n = exactInt64(val) { proposedAvailStorage = n }
                mutations.append(mutation)
                continue
            }
            if norm == "spooffeatureoverrides" {
                guard let obj = val.objectValue else {
                    errors.append("\(rawKey): expected JSON object of {featureKey: bool|null}.")
                    continue
                }
                var parsed: [String: FeatureOverrideOp] = [:]
                for (fk, fv) in obj {
                    if fk.isEmpty || fk.contains("\0") {
                        errors.append("\(rawKey): invalid feature key '\(fk)'.")
                        continue
                    }
                    if case .null = fv {
                        parsed[fk] = .reset
                    } else if let b = fv.boolValue {
                        parsed[fk] = .set(b)
                    } else {
                        errors.append("\(rawKey).\(fk): expected boolean or null.")
                    }
                }
                let finalParsed = parsed
                mutations.append(ProfileMutation(label: "spoofFeatureOverrides") { c in
                    for (fk, op) in finalParsed {
                        switch op {
                        case .set(let b): c.spoofFeatureOverrides[fk] = b
                        case .reset: c.spoofFeatureOverrides.removeValue(forKey: fk)
                        }
                    }
                    return "spoofFeatureOverrides: updated \(finalParsed.count) key(s)"
                })
                continue
            }
            if !errors.contains(where: { $0.hasPrefix("\(rawKey):") }) {
                errors.append("\(rawKey): unknown container profile field.")
            }
        }

        if proposedRotate && LCContainerView.parseRotationOSMajors(proposedRotateMajors) == nil {
            errors.append("rotateOSMajorVersions: must be comma-separated integers 1...99 when rotateSpoofProfileOnLaunch is true (e.g. '26,27').")
        }
        if proposedAvailStorage > proposedTotalStorage {
            errors.append("spoofStorageAvailableCapacity (\(proposedAvailStorage)) cannot exceed spoofStorageTotalCapacity (\(proposedTotalStorage)).")
        }

        if !errors.isEmpty {
            return errorOutcome("Profile update rejected (no changes applied):\n" + errors.map { "- \($0)" }.joined(separator: "\n"))
        }

        var changes = mutations.map { $0.apply(container) }
        if container.strictTestMode {
            container.isolateAppGroup = true
            container.isolateWebViewData = true
            container.blockDeviceInfoReads = true
        }
        if hardwareModelUpdated && !variantIdUpdated && !container.spoofDeviceVariantId.isEmpty,
           let spec = LCDeviceModelSpec.find(variantId: container.spoofDeviceVariantId),
           spec.hwMachine != container.spoofHardwareModel {
            container.spoofDeviceVariantId = ""
            changes.append("spoofDeviceVariantId: cleared (mismatched updated spoofHardwareModel)")
        }

        do {
            try persistContainerProfile(app: app, container: container)
        } catch {
            return errorOutcome(error.localizedDescription)
        }
        return LCAgentToolExecutionOutcome(
            content: LCAgentKeychain.scrubSecrets(
                from: "Updated profile for '\(container.name)':\n" + changes.map { "- \($0)" }.joined(separator: "\n")
            )
        )
    }

    @MainActor
    private static let profileBoolKeyPaths: [String: (String, ReferenceWritableKeyPath<LCContainer, Bool>)] = [
        "isolateappgroup": ("isolateAppGroup", \.isolateAppGroup),
        "isolatewebviewdata": ("isolateWebViewData", \.isolateWebViewData),
        "spoofidentifierforvendor": ("spoofIdentifierForVendor", \.spoofIdentifierForVendor),
        "stricttestmode": ("strictTestMode", \.strictTestMode),
        "strictautowipeonexit": ("strictAutoWipeOnExit", \.strictAutoWipeOnExit),
        "blockdeviceinforeads": ("blockDeviceInfoReads", \.blockDeviceInfoReads),
        "spoofprofileenabled": ("spoofProfileEnabled", \.spoofProfileEnabled),
        "rotatespoofprofileonlaunch": ("rotateSpoofProfileOnLaunch", \.rotateSpoofProfileOnLaunch),
        "rotateusesrealdevicetemplates": ("rotateUsesRealDeviceTemplates", \.rotateUsesRealDeviceTemplates),
        "spoofidentitycategoryenabled": ("spoofIdentityCategoryEnabled", \.spoofIdentityCategoryEnabled),
        "spoofsystemcategoryenabled": ("spoofSystemCategoryEnabled", \.spoofSystemCategoryEnabled),
        "spoofdisplaycategoryenabled": ("spoofDisplayCategoryEnabled", \.spoofDisplayCategoryEnabled),
        "spooflocalecategoryenabled": ("spoofLocaleCategoryEnabled", \.spoofLocaleCategoryEnabled),
        "spoofbatterycategoryenabled": ("spoofBatteryCategoryEnabled", \.spoofBatteryCategoryEnabled),
        "spooftelephonycategoryenabled": ("spoofTelephonyCategoryEnabled", \.spoofTelephonyCategoryEnabled),
        "spoofnetworkheaderscategoryenabled": ("spoofNetworkHeadersCategoryEnabled", \.spoofNetworkHeadersCategoryEnabled),
        "spoofaccessibilitycategoryenabled": ("spoofAccessibilityCategoryEnabled", \.spoofAccessibilityCategoryEnabled),
        "spoofstoragecategoryenabled": ("spoofStorageCategoryEnabled", \.spoofStorageCategoryEnabled),
        "spoofnetworkenvironmentcategoryenabled": ("spoofNetworkEnvironmentCategoryEnabled", \.spoofNetworkEnvironmentCategoryEnabled),
        "spoofaudiocategoryenabled": ("spoofAudioCategoryEnabled", \.spoofAudioCategoryEnabled),
        "spoofgraphicscategoryenabled": ("spoofGraphicsCategoryEnabled", \.spoofGraphicsCategoryEnabled),
        "spoofwebviewcategoryenabled": ("spoofWebViewCategoryEnabled", \.spoofWebViewCategoryEnabled),
        "spoofappprivacycategoryenabled": ("spoofAppPrivacyCategoryEnabled", \.spoofAppPrivacyCategoryEnabled),
        "spoofsensorsanduserdatacategoryenabled": ("spoofSensorsAndUserDataCategoryEnabled", \.spoofSensorsAndUserDataCategoryEnabled),
        "spooflowpowermodeenabled": ("spoofLowPowerModeEnabled", \.spoofLowPowerModeEnabled),
        "spoofsubscribersiminsertedenabled": ("spoofSubscriberSIMInsertedEnabled", \.spoofSubscriberSIMInsertedEnabled),
        "spoofsubscribersiminserted": ("spoofSubscriberSIMInserted", \.spoofSubscriberSIMInserted),
        "spoofaudiootherplaying": ("spoofAudioOtherPlaying", \.spoofAudioOtherPlaying),
        "spoofgraphicssupportsraytracing": ("spoofGraphicsSupportsRayTracing", \.spoofGraphicsSupportsRayTracing),
        "spoofgraphicssupportsallfamilies": ("spoofGraphicsSupportsAllFamilies", \.spoofGraphicsSupportsAllFamilies)
    ]

    @MainActor
    private static let profilePlainStringKeyPaths: [String: (String, ReferenceWritableKeyPath<LCContainer, String>)] = [
        "rotateosmajorversions": ("rotateOSMajorVersions", \.rotateOSMajorVersions),
        "spoofdevicevariantid": ("spoofDeviceVariantId", \.spoofDeviceVariantId),
        "spoofdevicename": ("spoofDeviceName", \.spoofDeviceName),
        "spoofdevicemodel": ("spoofDeviceModel", \.spoofDeviceModel),
        "spoofsystemname": ("spoofSystemName", \.spoofSystemName),
        "spoofsubscriberidentifier": ("spoofSubscriberIdentifier", \.spoofSubscriberIdentifier),
        "spoofradioaccesstechnology": ("spoofRadioAccessTechnology", \.spoofRadioAccessTechnology),
        "spoofhardwaremodel": ("spoofHardwareModel", \.spoofHardwareModel),
        "spoofhostname": ("spoofHostName", \.spoofHostName),
        "spoofboardmodel": ("spoofBoardModel", \.spoofBoardModel),
        "spoofpreferredcontentsizecategory": ("spoofPreferredContentSizeCategory", \.spoofPreferredContentSizeCategory),
        "spoofgpuname": ("spoofGPUName", \.spoofGPUName),
        "spoofstoragevolumename": ("spoofStorageVolumeName", \.spoofStorageVolumeName),
        "spoofstoragevolumeuuid": ("spoofStorageVolumeUUID", \.spoofStorageVolumeUUID),
        "spoofcustomuseragent": ("spoofCustomUserAgent", \.spoofCustomUserAgent),
        "spoofwebglvendor": ("spoofWebGLVendor", \.spoofWebGLVendor),
        "spoofwebglrenderer": ("spoofWebGLRenderer", \.spoofWebGLRenderer),
        "spoofwebcanvasseed": ("spoofWebCanvasSeed", \.spoofWebCanvasSeed)
    ]

    @MainActor
    private static func buildProfileBoolMutation(
        norm: String,
        rawKey: String,
        val: LCJSONValue,
        errors: inout [String]
    ) -> ProfileMutation? {
        guard let (name, kp) = profileBoolKeyPaths[norm] else { return nil }
        guard let next = val.boolValue else {
            errors.append("\(rawKey): expected boolean.")
            return nil
        }
        return ProfileMutation(label: name) { c in
            let prev = c[keyPath: kp]
            c[keyPath: kp] = next
            return prev == next ? "\(name): \(next) (unchanged)" : "\(name): \(prev) -> \(next)"
        }
    }

    @MainActor
    private static func buildProfileStringMutation(
        norm: String,
        rawKey: String,
        val: LCJSONValue,
        errors: inout [String]
    ) -> ProfileMutation? {
        if norm == "spoofedidentifier" || norm == "spoofedidentifierforvendor" {
            if case .null = val {
                return ProfileMutation(label: "spoofedIdentifier") { c in
                    c.spoofedIdentifier = nil
                    return "spoofedIdentifier: cleared"
                }
            }
            guard let raw = val.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                errors.append("\(rawKey): expected UUID string or null.")
                return nil
            }
            if raw.isEmpty {
                return ProfileMutation(label: "spoofedIdentifier") { c in
                    c.spoofedIdentifier = nil
                    return "spoofedIdentifier: cleared"
                }
            }
            guard let uuid = UUID(uuidString: raw) else {
                errors.append("\(rawKey): invalid UUID '\(raw)'.")
                return nil
            }
            let normalized = uuid.uuidString
            return ProfileMutation(label: "spoofedIdentifier") { c in
                let prev = c.spoofedIdentifier ?? "nil"
                c.spoofedIdentifier = normalized
                return "spoofedIdentifier: \(prev) -> \(normalized)"
            }
        }

        if let (name, kp) = profilePlainStringKeyPaths[norm] {
            guard let raw = val.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                errors.append("\(rawKey): expected string.")
                return nil
            }
            return ProfileMutation(label: name) { c in
                let prev = c[keyPath: kp]
                c[keyPath: kp] = raw
                return prev == raw ? "\(name): '\(raw)' (unchanged)" : "\(name): '\(prev)' -> '\(raw)'"
            }
        }

        switch norm {
        case "spoofsystemversion":
            guard let raw = val.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                errors.append("\(rawKey): expected string.")
                return nil
            }
            if !raw.isEmpty && !LCContainerView.isValidSystemVersion(raw) {
                errors.append("\(rawKey): must match e.g. '27', '27.2', or '27.2.1'.")
                return nil
            }
            return ProfileMutation(label: "spoofSystemVersion") { c in
                let prev = c.spoofSystemVersion
                c.spoofSystemVersion = raw
                return "spoofSystemVersion: '\(prev)' -> '\(raw)'"
            }
        case "spooflocaleidentifier":
            guard let raw = val.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                errors.append("\(rawKey): expected string.")
                return nil
            }
            let normalized: String
            if raw.isEmpty {
                normalized = ""
            } else if let valid = LCContainerView.normalizedLocaleIdentifier(raw) {
                normalized = valid
            } else {
                errors.append("\(rawKey): invalid locale identifier '\(raw)'.")
                return nil
            }
            return ProfileMutation(label: "spoofLocaleIdentifier") { c in
                let prev = c.spoofLocaleIdentifier
                c.spoofLocaleIdentifier = normalized
                return "spoofLocaleIdentifier: '\(prev)' -> '\(normalized)'"
            }
        case "spooftimezoneidentifier":
            guard let raw = val.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                errors.append("\(rawKey): expected string.")
                return nil
            }
            let normalized: String
            if raw.isEmpty {
                normalized = ""
            } else if let valid = LCContainerView.normalizedTimeZoneIdentifier(raw) {
                normalized = valid
            } else {
                errors.append("\(rawKey): invalid time zone '\(raw)'.")
                return nil
            }
            return ProfileMutation(label: "spoofTimeZoneIdentifier") { c in
                let prev = c.spoofTimeZoneIdentifier
                c.spoofTimeZoneIdentifier = normalized
                return "spoofTimeZoneIdentifier: '\(prev)' -> '\(normalized)'"
            }
        case "spoofsubscribercarriertokenbase64":
            guard let raw = val.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                errors.append("\(rawKey): expected Base64 string.")
                return nil
            }
            if !raw.isEmpty && Data(base64Encoded: raw) == nil {
                errors.append("\(rawKey): invalid Base64.")
                return nil
            }
            return ProfileMutation(label: "spoofSubscriberCarrierTokenBase64") { c in
                c.spoofSubscriberCarrierTokenBase64 = raw
                return "spoofSubscriberCarrierTokenBase64: updated (\(raw.count) chars)"
            }
        case "spoofkernelversion":
            guard let raw = val.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                errors.append("\(rawKey): expected non-empty string.")
                return nil
            }
            return ProfileMutation(label: "spoofKernelVersion") { c in
                let prev = c.spoofKernelVersion
                c.spoofKernelVersion = raw
                return "spoofKernelVersion: '\(prev)' -> '\(raw)'"
            }
        default:
            return nil
        }
    }

    @MainActor
    private struct DoubleFieldSpec {
        let name: String
        let keyPath: ReferenceWritableKeyPath<LCContainer, Double>
        let min: Double
        let max: Double
        let exclusiveMin: Bool
    }

    @MainActor
    private struct IntFieldSpec {
        let name: String
        let keyPath: ReferenceWritableKeyPath<LCContainer, Int>
        let min: Int
        let max: Int
    }

    @MainActor
    private struct Int64FieldSpec {
        let name: String
        let keyPath: ReferenceWritableKeyPath<LCContainer, Int64>
        let min: Int64
    }

    @MainActor
    private static let profileDoubleSpecs: [String: DoubleFieldSpec] = [
        "spoofbatterylevel": .init(name: "spoofBatteryLevel", keyPath: \.spoofBatteryLevel, min: 0, max: 1, exclusiveMin: false),
        "spoofscreenwidth": .init(name: "spoofScreenWidth", keyPath: \.spoofScreenWidth, min: 0, max: 16_384, exclusiveMin: true),
        "spoofscreenheight": .init(name: "spoofScreenHeight", keyPath: \.spoofScreenHeight, min: 0, max: 16_384, exclusiveMin: true),
        "spoofscreenscale": .init(name: "spoofScreenScale", keyPath: \.spoofScreenScale, min: 0, max: 8, exclusiveMin: true),
        "spoofscreennativescale": .init(name: "spoofScreenNativeScale", keyPath: \.spoofScreenNativeScale, min: 0, max: 8, exclusiveMin: true),
        "spoofscreenbrightness": .init(name: "spoofScreenBrightness", keyPath: \.spoofScreenBrightness, min: 0, max: 1, exclusiveMin: false),
        "spoofsafeareatop": .init(name: "spoofSafeAreaTop", keyPath: \.spoofSafeAreaTop, min: 0, max: 1000, exclusiveMin: false),
        "spoofsafearealeft": .init(name: "spoofSafeAreaLeft", keyPath: \.spoofSafeAreaLeft, min: 0, max: 1000, exclusiveMin: false),
        "spoofsafeareabottom": .init(name: "spoofSafeAreaBottom", keyPath: \.spoofSafeAreaBottom, min: 0, max: 1000, exclusiveMin: false),
        "spoofsafearearight": .init(name: "spoofSafeAreaRight", keyPath: \.spoofSafeAreaRight, min: 0, max: 1000, exclusiveMin: false),
        "spoofaudiooutputvolume": .init(name: "spoofAudioOutputVolume", keyPath: \.spoofAudioOutputVolume, min: 0, max: 1, exclusiveMin: false),
        "spoofaudiosamplerate": .init(name: "spoofAudioSampleRate", keyPath: \.spoofAudioSampleRate, min: 0, max: 384_000, exclusiveMin: true),
        "spoofaudiooutputlatency": .init(name: "spoofAudioOutputLatency", keyPath: \.spoofAudioOutputLatency, min: 0, max: 60, exclusiveMin: false),
        "spoofaudioinputlatency": .init(name: "spoofAudioInputLatency", keyPath: \.spoofAudioInputLatency, min: 0, max: 60, exclusiveMin: false)
    ]

    @MainActor
    private static let profileIntSpecs: [String: IntFieldSpec] = [
        "spoofbatterystate": .init(name: "spoofBatteryState", keyPath: \.spoofBatteryState, min: 0, max: 3),
        "spoofcputype": .init(name: "spoofCPUType", keyPath: \.spoofCPUType, min: 1, max: Int.max),
        "spoofcpusubtype": .init(name: "spoofCPUSubtype", keyPath: \.spoofCPUSubtype, min: 0, max: Int.max),
        "spoofprocessorcount": .init(name: "spoofProcessorCount", keyPath: \.spoofProcessorCount, min: 1, max: 256),
        "spoofthermalstate": .init(name: "spoofThermalState", keyPath: \.spoofThermalState, min: 0, max: 3),
        "spoofmaximumframespersecond": .init(name: "spoofMaximumFramesPerSecond", keyPath: \.spoofMaximumFramesPerSecond, min: 1, max: 480),
        "spoofuserinterfacestyle": .init(name: "spoofUserInterfaceStyle", keyPath: \.spoofUserInterfaceStyle, min: 0, max: 2),
        "spoofaccessibilitycontrast": .init(name: "spoofAccessibilityContrast", keyPath: \.spoofAccessibilityContrast, min: 0, max: 2),
        "spoofdisplaygamut": .init(name: "spoofDisplayGamut", keyPath: \.spoofDisplayGamut, min: 0, max: 2),
        "spoofhorizontalsizeclass": .init(name: "spoofHorizontalSizeClass", keyPath: \.spoofHorizontalSizeClass, min: 0, max: 2),
        "spoofverticalsizeclass": .init(name: "spoofVerticalSizeClass", keyPath: \.spoofVerticalSizeClass, min: 0, max: 2),
        "spoofaudiooutputchannels": .init(name: "spoofAudioOutputChannels", keyPath: \.spoofAudioOutputChannels, min: 0, max: 64),
        "spoofaudioinputchannels": .init(name: "spoofAudioInputChannels", keyPath: \.spoofAudioInputChannels, min: 0, max: 64),
        "spoofwebcolordepth": .init(name: "spoofWebColorDepth", keyPath: \.spoofWebColorDepth, min: 1, max: 64)
    ]

    @MainActor
    private static let profileInt64Specs: [String: Int64FieldSpec] = [
        "spoofboottime": .init(name: "spoofBootTime", keyPath: \.spoofBootTime, min: 1),
        "spoofphysicalmemory": .init(name: "spoofPhysicalMemory", keyPath: \.spoofPhysicalMemory, min: 1),
        "spoofstoragetotalcapacity": .init(name: "spoofStorageTotalCapacity", keyPath: \.spoofStorageTotalCapacity, min: 1),
        "spoofstorageavailablecapacity": .init(name: "spoofStorageAvailableCapacity", keyPath: \.spoofStorageAvailableCapacity, min: 0),
        "spoofgpuworkingsetsize": .init(name: "spoofGPUWorkingSetSize", keyPath: \.spoofGPUWorkingSetSize, min: 1),
        "spoofstoragefilecreationtime": .init(name: "spoofStorageFileCreationTime", keyPath: \.spoofStorageFileCreationTime, min: 0),
        "spoofstoragevolumecreationtime": .init(name: "spoofStorageVolumeCreationTime", keyPath: \.spoofStorageVolumeCreationTime, min: 0)
    ]

    @MainActor
    private static func buildProfileNumericMutation(
        norm: String,
        rawKey: String,
        val: LCJSONValue,
        errors: inout [String]
    ) -> ProfileMutation? {
        if let spec = profileDoubleSpecs[norm] {
            guard let num = val.doubleValue, num.isFinite else {
                errors.append("\(rawKey): expected finite number.")
                return nil
            }
            let minOK = spec.exclusiveMin ? (num > spec.min) : (num >= spec.min)
            guard minOK && num <= spec.max else {
                let op = spec.exclusiveMin ? ">" : ">="
                errors.append("\(rawKey): must be \(op) \(spec.min) and <= \(spec.max).")
                return nil
            }
            return ProfileMutation(label: spec.name) { c in
                let prev = c[keyPath: spec.keyPath]
                c[keyPath: spec.keyPath] = num
                return "\(spec.name): \(prev) -> \(num)"
            }
        }
        if let spec = profileIntSpecs[norm] {
            guard let rawInt = exactInt64(val), rawInt >= Int64(spec.min), rawInt <= Int64(spec.max) else {
                errors.append("\(rawKey): expected integer in \(spec.min)...\(spec.max).")
                return nil
            }
            let next = Int(rawInt)
            return ProfileMutation(label: spec.name) { c in
                let prev = c[keyPath: spec.keyPath]
                c[keyPath: spec.keyPath] = next
                return "\(spec.name): \(prev) -> \(next)"
            }
        }
        if let spec = profileInt64Specs[norm] {
            guard let next = exactInt64(val), next >= spec.min else {
                errors.append("\(rawKey): expected integer >= \(spec.min).")
                return nil
            }
            return ProfileMutation(label: spec.name) { c in
                let prev = c[keyPath: spec.keyPath]
                c[keyPath: spec.keyPath] = next
                return "\(spec.name): \(prev) -> \(next)"
            }
        }
        return nil
    }
}
