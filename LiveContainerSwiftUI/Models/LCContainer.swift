//
//  LCAppInfo.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/12/5.
//

import Foundation

/// Runtime interception telemetry recorded inside a container by `ModuleLoader` hooks.
struct LCProfileRuntimeTelemetry: Equatable, Sendable {
    let spoofProfileEnabled: Bool
    let blockDeviceInfoReads: Bool
    let realHostMachine: String
    let spoofedHardwareModel: String
    let spoofedBoardModel: String
    let spoofedSystemVersion: String
    let hardwareInterceptions: Int
    let networkInterceptions: Int
    let webkitInterceptions: Int
    let updatedAt: Date?

    var totalInterceptions: Int {
        hardwareInterceptions + networkInterceptions + webkitInterceptions
    }
}

/// Persistent per-container isolation and device-fingerprint spoof configuration
/// serialized to `LCContainerInfo.plist`.
@MainActor
class LCContainer : ObservableObject, Hashable {
    @Published var folderName : String
    @Published var name : String
    @Published var isShared : Bool
    
    @Published var storageBookMark: Data?
    @Published var resolvedContainerURL: URL?
    @Published var bookmarkResolved = false
    
    @Published var isolateAppGroup : Bool
    @Published var isolateWebViewData: Bool

    @Published var spoofIdentifierForVendor : Bool {
        didSet {
            if spoofIdentifierForVendor && spoofedIdentifier == nil {
                spoofedIdentifier = UUID().uuidString
            }
        }
    }
    public var spoofedIdentifier: String?
    @Published var strictTestMode: Bool
    @Published var strictAutoWipeOnExit: Bool
    @Published var blockDeviceInfoReads: Bool
    @Published var spoofProfileEnabled: Bool
    @Published var rotateSpoofProfileOnLaunch: Bool
    @Published var rotateOSMajorVersions: String
    @Published var rotateUsesRealDeviceTemplates: Bool
    @Published var spoofIdentityCategoryEnabled: Bool
    @Published var spoofSystemCategoryEnabled: Bool
    @Published var spoofDisplayCategoryEnabled: Bool
    @Published var spoofLocaleCategoryEnabled: Bool
    @Published var spoofBatteryCategoryEnabled: Bool
    @Published var spoofTelephonyCategoryEnabled: Bool
    @Published var spoofNetworkHeadersCategoryEnabled: Bool
    @Published var spoofAccessibilityCategoryEnabled: Bool
    @Published var spoofStorageCategoryEnabled: Bool
    @Published var spoofNetworkEnvironmentCategoryEnabled: Bool
    @Published var spoofAudioCategoryEnabled: Bool
    @Published var spoofGraphicsCategoryEnabled: Bool
    @Published var spoofWebViewCategoryEnabled: Bool
    @Published var spoofAppPrivacyCategoryEnabled: Bool
    @Published var spoofSensorsAndUserDataCategoryEnabled: Bool
    @Published var spoofDeviceName: String
    @Published var spoofDeviceModel: String
    @Published var spoofSystemName: String
    @Published var spoofSystemVersion: String
    @Published var spoofLocaleIdentifier: String
    @Published var spoofTimeZoneIdentifier: String
    @Published var spoofBatteryLevel: Double
    @Published var spoofBatteryState: Int
    @Published var spoofLowPowerModeEnabled: Bool
    @Published var spoofSubscriberIdentifier: String
    @Published var spoofSubscriberCarrierTokenBase64: String
    @Published var spoofSubscriberSIMInsertedEnabled: Bool
    @Published var spoofSubscriberSIMInserted: Bool
    @Published var spoofRadioAccessTechnology: String
    @Published var spoofHardwareModel: String
    @Published var spoofDeviceVariantId: String
    @Published var spoofHostName: String
    @Published var spoofBoardModel: String
    @Published var spoofKernelVersion: String
    @Published var spoofBootTime: Int64
    @Published var spoofCPUType: Int
    @Published var spoofCPUSubtype: Int
    @Published var spoofProcessorCount: Int
    @Published var spoofPhysicalMemory: Int64
    @Published var spoofThermalState: Int
    @Published var spoofScreenWidth: Double
    @Published var spoofScreenHeight: Double
    @Published var spoofScreenScale: Double
    @Published var spoofScreenNativeScale: Double
    @Published var spoofMaximumFramesPerSecond: Int
    @Published var spoofScreenBrightness: Double
    @Published var spoofUserInterfaceStyle: Int
    @Published var spoofAccessibilityContrast: Int
    @Published var spoofDisplayGamut: Int
    @Published var spoofHorizontalSizeClass: Int
    @Published var spoofVerticalSizeClass: Int
    @Published var spoofPreferredContentSizeCategory: String
    @Published var spoofSafeAreaTop: Double
    @Published var spoofSafeAreaLeft: Double
    @Published var spoofSafeAreaBottom: Double
    @Published var spoofSafeAreaRight: Double
    @Published var spoofStorageTotalCapacity: Int64
    @Published var spoofStorageAvailableCapacity: Int64
    @Published var spoofGPUName: String
    @Published var spoofAudioOutputVolume: Double
    @Published var spoofAudioSampleRate: Double
    @Published var spoofAudioOutputLatency: Double
    @Published var spoofAudioInputLatency: Double
    @Published var spoofAudioOtherPlaying: Bool
    @Published var spoofAudioOutputChannels: Int
    @Published var spoofAudioInputChannels: Int
    @Published var spoofGPUWorkingSetSize: Int64
    @Published var spoofGraphicsSupportsRayTracing: Bool
    @Published var spoofGraphicsSupportsAllFamilies: Bool
    @Published var spoofStorageVolumeName: String
    @Published var spoofStorageVolumeUUID: String
    @Published var spoofStorageFileCreationTime: Int64
    @Published var spoofStorageVolumeCreationTime: Int64
    @Published var spoofCustomUserAgent: String
    @Published var spoofWebGLVendor: String
    @Published var spoofWebGLRenderer: String
    @Published var spoofWebCanvasSeed: String
    @Published var spoofWebColorDepth: Int
    @Published var spoofFeatureOverrides: [String: Bool]
    private var infoDict : [String:Any]?
    public var containerURL : URL {
        if let resolvedContainerURL {
            return resolvedContainerURL
        }
        
        if isShared {
            return LCPath.lcGroupDataPath.appendingPathComponent("\(folderName)")
        } else {
            return LCPath.dataPath.appendingPathComponent("\(folderName)")
        }
    }
    private var infoDictUrl : URL {
        return containerURL.appendingPathComponent("LCContainerInfo.plist")
    }
    public var keychainGroupId : Int {
        get {
            if infoDict == nil {
                infoDict = NSDictionary(contentsOf: infoDictUrl) as? [String : Any]
            }
            guard let infoDict else {
                return -1
            }
            return infoDict["keychainGroupId"] as? Int ?? -1
        }
    }
    
    public var appIdentifier : String? {
        get {
            if infoDict == nil {
                infoDict = NSDictionary(contentsOf: infoDictUrl) as? [String : Any]
            }
            guard let infoDict else {
                return nil
            }
            return infoDict["appIdentifier"] as? String ?? nil
        }
    }
    
    init(
        folderName: String,
        name: String,
        isShared : Bool,
        isolateAppGroup: Bool = false,
        isolateWebViewData: Bool = false,
        spoofIdentifierForVendor: Bool = false,
        strictTestMode: Bool = false,
        strictAutoWipeOnExit: Bool = false,
        blockDeviceInfoReads: Bool = false,
        spoofProfileEnabled: Bool = false,
        rotateSpoofProfileOnLaunch: Bool = false,
        rotateOSMajorVersions: String = "18,26,27",
        rotateUsesRealDeviceTemplates: Bool = true,
        spoofIdentityCategoryEnabled: Bool = true,
        spoofSystemCategoryEnabled: Bool = true,
        spoofDisplayCategoryEnabled: Bool = true,
        spoofLocaleCategoryEnabled: Bool = true,
        spoofBatteryCategoryEnabled: Bool = true,
        spoofTelephonyCategoryEnabled: Bool = true,
        spoofNetworkHeadersCategoryEnabled: Bool = true,
        spoofAccessibilityCategoryEnabled: Bool = true,
        spoofStorageCategoryEnabled: Bool = true,
        spoofNetworkEnvironmentCategoryEnabled: Bool = true,
        spoofAudioCategoryEnabled: Bool = true,
        spoofGraphicsCategoryEnabled: Bool = true,
        spoofWebViewCategoryEnabled: Bool = true,
        spoofAppPrivacyCategoryEnabled: Bool = true,
        spoofSensorsAndUserDataCategoryEnabled: Bool = false,
        spoofDeviceVariantId: String = "",
        spoofDeviceName: String = "",
        spoofDeviceModel: String = "",
        spoofSystemName: String = "",
        spoofSystemVersion: String = "",
        spoofLocaleIdentifier: String = "",
        spoofTimeZoneIdentifier: String = "",
        spoofBatteryLevel: Double = 0.8,
        spoofBatteryState: Int = 2,
        spoofLowPowerModeEnabled: Bool = false,
        spoofSubscriberIdentifier: String = "",
        spoofSubscriberCarrierTokenBase64: String = "",
        spoofSubscriberSIMInsertedEnabled: Bool = false,
        spoofSubscriberSIMInserted: Bool = false,
        spoofRadioAccessTechnology: String = "",
        spoofHardwareModel: String = "",
        spoofHostName: String = "",
        spoofBoardModel: String = "",
        spoofKernelVersion: String = LCDeviceModelSpec.currentKernelVersion,
        spoofBootTime: Int64 = Int64(Date().timeIntervalSince1970 - ProcessInfo.processInfo.systemUptime),
        spoofCPUType: Int = 16_777_228,
        spoofCPUSubtype: Int = 2,
        spoofProcessorCount: Int = 6,
        spoofPhysicalMemory: Int64 = 8_589_934_592,
        spoofThermalState: Int = 0,
        spoofScreenWidth: Double = 1206,
        spoofScreenHeight: Double = 2622,
        spoofScreenScale: Double = 3,
        spoofScreenNativeScale: Double = 3,
        spoofMaximumFramesPerSecond: Int = 120,
        spoofScreenBrightness: Double = 0.5,
        spoofUserInterfaceStyle: Int = 0,
        spoofAccessibilityContrast: Int = 0,
        spoofDisplayGamut: Int = 2,
        spoofHorizontalSizeClass: Int = 1,
        spoofVerticalSizeClass: Int = 2,
        spoofPreferredContentSizeCategory: String = "UICTContentSizeCategoryL",
        spoofSafeAreaTop: Double = 62,
        spoofSafeAreaLeft: Double = 0,
        spoofSafeAreaBottom: Double = 34,
        spoofSafeAreaRight: Double = 0,
        spoofStorageTotalCapacity: Int64 = 274_877_906_944,
        spoofStorageAvailableCapacity: Int64 = 137_438_953_472,
        spoofGPUName: String = "Apple A19 Pro GPU",
        spoofAudioOutputVolume: Double = 0.5,
        spoofAudioSampleRate: Double = 48_000,
        spoofAudioOutputLatency: Double = 0.01,
        spoofAudioInputLatency: Double = 0.01,
        spoofAudioOtherPlaying: Bool = false,
        spoofAudioOutputChannels: Int = 2,
        spoofAudioInputChannels: Int = 1,
        spoofGPUWorkingSetSize: Int64 = 6_442_450_944,
        spoofGraphicsSupportsRayTracing: Bool = true,
        spoofGraphicsSupportsAllFamilies: Bool = false,
        spoofStorageVolumeName: String = "Data",
        spoofStorageVolumeUUID: String = "00000000-0000-0000-0000-000000000000",
        spoofStorageFileCreationTime: Int64 = 1_735_689_600,
        spoofStorageVolumeCreationTime: Int64 = 1_704_067_200,
        spoofCustomUserAgent: String = "",
        spoofWebGLVendor: String = "Apple Inc.",
        spoofWebGLRenderer: String = "Apple GPU",
        spoofWebCanvasSeed: String = "0xA53F91C2",
        spoofWebColorDepth: Int = 24,
        spoofFeatureOverrides: [String: Bool] = [:],
        bookmarkData: Data? = nil,
        resolvedContainerURL: URL? = nil
    ) {
        self.folderName = folderName
        self.name = name
        self.isShared = isShared
        self.isolateAppGroup = isolateAppGroup
        self.isolateWebViewData = isolateWebViewData
        self.spoofIdentifierForVendor = spoofIdentifierForVendor
        self.strictTestMode = strictTestMode
        self.strictAutoWipeOnExit = strictAutoWipeOnExit
        self.blockDeviceInfoReads = blockDeviceInfoReads
        self.spoofProfileEnabled = spoofProfileEnabled
        self.rotateSpoofProfileOnLaunch = rotateSpoofProfileOnLaunch
        self.rotateOSMajorVersions = rotateOSMajorVersions
        self.rotateUsesRealDeviceTemplates = rotateUsesRealDeviceTemplates
        self.spoofIdentityCategoryEnabled = spoofIdentityCategoryEnabled
        self.spoofSystemCategoryEnabled = spoofSystemCategoryEnabled
        self.spoofDisplayCategoryEnabled = spoofDisplayCategoryEnabled
        self.spoofLocaleCategoryEnabled = spoofLocaleCategoryEnabled
        self.spoofBatteryCategoryEnabled = spoofBatteryCategoryEnabled
        self.spoofTelephonyCategoryEnabled = spoofTelephonyCategoryEnabled
        self.spoofNetworkHeadersCategoryEnabled = spoofNetworkHeadersCategoryEnabled
        self.spoofAccessibilityCategoryEnabled = spoofAccessibilityCategoryEnabled
        self.spoofStorageCategoryEnabled = spoofStorageCategoryEnabled
        self.spoofNetworkEnvironmentCategoryEnabled = spoofNetworkEnvironmentCategoryEnabled
        self.spoofAudioCategoryEnabled = spoofAudioCategoryEnabled
        self.spoofGraphicsCategoryEnabled = spoofGraphicsCategoryEnabled
        self.spoofWebViewCategoryEnabled = spoofWebViewCategoryEnabled
        self.spoofAppPrivacyCategoryEnabled = spoofAppPrivacyCategoryEnabled
        self.spoofSensorsAndUserDataCategoryEnabled = spoofSensorsAndUserDataCategoryEnabled
        self.spoofDeviceVariantId = spoofDeviceVariantId
        self.spoofDeviceName = spoofDeviceName
        self.spoofDeviceModel = spoofDeviceModel
        self.spoofSystemName = spoofSystemName
        self.spoofSystemVersion = spoofSystemVersion
        self.spoofLocaleIdentifier = spoofLocaleIdentifier
        self.spoofTimeZoneIdentifier = spoofTimeZoneIdentifier
        self.spoofBatteryLevel = spoofBatteryLevel
        self.spoofBatteryState = spoofBatteryState
        self.spoofLowPowerModeEnabled = spoofLowPowerModeEnabled
        self.spoofSubscriberIdentifier = spoofSubscriberIdentifier
        self.spoofSubscriberCarrierTokenBase64 = spoofSubscriberCarrierTokenBase64
        self.spoofSubscriberSIMInsertedEnabled = spoofSubscriberSIMInsertedEnabled
        self.spoofSubscriberSIMInserted = spoofSubscriberSIMInserted
        self.spoofRadioAccessTechnology = spoofRadioAccessTechnology
        self.spoofHardwareModel = spoofHardwareModel
        self.spoofHostName = spoofHostName
        self.spoofBoardModel = spoofBoardModel
        self.spoofKernelVersion = spoofKernelVersion
        self.spoofBootTime = spoofBootTime
        self.spoofCPUType = spoofCPUType
        self.spoofCPUSubtype = spoofCPUSubtype
        self.spoofProcessorCount = spoofProcessorCount
        self.spoofPhysicalMemory = spoofPhysicalMemory
        self.spoofThermalState = spoofThermalState
        self.spoofScreenWidth = spoofScreenWidth
        self.spoofScreenHeight = spoofScreenHeight
        self.spoofScreenScale = spoofScreenScale
        self.spoofScreenNativeScale = spoofScreenNativeScale
        self.spoofMaximumFramesPerSecond = spoofMaximumFramesPerSecond
        self.spoofScreenBrightness = spoofScreenBrightness
        self.spoofUserInterfaceStyle = spoofUserInterfaceStyle
        self.spoofAccessibilityContrast = spoofAccessibilityContrast
        self.spoofDisplayGamut = spoofDisplayGamut
        self.spoofHorizontalSizeClass = spoofHorizontalSizeClass
        self.spoofVerticalSizeClass = spoofVerticalSizeClass
        self.spoofPreferredContentSizeCategory = spoofPreferredContentSizeCategory
        self.spoofSafeAreaTop = spoofSafeAreaTop
        self.spoofSafeAreaLeft = spoofSafeAreaLeft
        self.spoofSafeAreaBottom = spoofSafeAreaBottom
        self.spoofSafeAreaRight = spoofSafeAreaRight
        self.spoofStorageTotalCapacity = spoofStorageTotalCapacity
        self.spoofStorageAvailableCapacity = spoofStorageAvailableCapacity
        self.spoofGPUName = spoofGPUName
        self.spoofAudioOutputVolume = spoofAudioOutputVolume
        self.spoofAudioSampleRate = spoofAudioSampleRate
        self.spoofAudioOutputLatency = spoofAudioOutputLatency
        self.spoofAudioInputLatency = spoofAudioInputLatency
        self.spoofAudioOtherPlaying = spoofAudioOtherPlaying
        self.spoofAudioOutputChannels = spoofAudioOutputChannels
        self.spoofAudioInputChannels = spoofAudioInputChannels
        self.spoofGPUWorkingSetSize = spoofGPUWorkingSetSize
        self.spoofGraphicsSupportsRayTracing = spoofGraphicsSupportsRayTracing
        self.spoofGraphicsSupportsAllFamilies = spoofGraphicsSupportsAllFamilies
        self.spoofStorageVolumeName = spoofStorageVolumeName
        self.spoofStorageVolumeUUID = spoofStorageVolumeUUID
        self.spoofStorageFileCreationTime = spoofStorageFileCreationTime
        self.spoofStorageVolumeCreationTime = spoofStorageVolumeCreationTime
        self.spoofCustomUserAgent = spoofCustomUserAgent
        self.spoofWebGLVendor = spoofWebGLVendor
        self.spoofWebGLRenderer = spoofWebGLRenderer
        self.spoofWebCanvasSeed = spoofWebCanvasSeed
        self.spoofWebColorDepth = spoofWebColorDepth
        self.spoofFeatureOverrides = spoofFeatureOverrides
        self.storageBookMark = bookmarkData
        self.resolvedContainerURL = resolvedContainerURL
    }
    
    convenience init(infoDict : [String : Any], isShared : Bool) {
        let bookmarkData : Data? = infoDict["bookmarkData"] as? Data

        self.init(
            folderName: infoDict["folderName"] as? String ?? "ERROR",
            name: infoDict["name"] as? String ?? "ERROR",
            isShared: isShared,
            bookmarkData: bookmarkData,
            resolvedContainerURL: nil
        )

        if let bookmarkData {
            do {
                var isStale = false
                let url = try URL(resolvingBookmarkData: bookmarkData, bookmarkDataIsStale: &isStale)
                self.resolvedContainerURL = url
            } catch {
                print(error.localizedDescription)
            }
            self.bookmarkResolved = true
        }

        do {
            let fm = FileManager.default
            if !fm.fileExists(atPath: infoDictUrl.deletingLastPathComponent().path) {
                try fm.createDirectory(at: infoDictUrl.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            let plistInfo = try PropertyListSerialization.propertyList(from: Data(contentsOf: infoDictUrl), format: nil)
            if let plistInfo = plistInfo as? [String : Any] {
                applyPlistDictionary(plistInfo, updateName: false)
            }
        } catch {

        }
    }

    /// Creates a newly initialized container and optionally applies the user's
    /// configured global default profile preset from Main Settings.
    static func makeNewContainer(
        folderName: String,
        name: String,
        isShared: Bool,
        bookmarkData: Data? = nil,
        resolvedContainerURL: URL? = nil,
        applyGlobalDefaultPreset: Bool = true
    ) -> LCContainer {
        let container = LCContainer(
            folderName: folderName,
            name: name,
            isShared: isShared,
            bookmarkData: bookmarkData,
            resolvedContainerURL: resolvedContainerURL
        )
        if applyGlobalDefaultPreset {
            LCProfilePresetStore.applyConfiguredDefault(to: container)
        }
        return container
    }

    /// Returns whether a granular sub-feature key is enabled according to explicit
    /// container overrides or the shared default policy in `LCDeviceProfileCatalog.h`.
    func isSpoofFeatureEnabled(_ key: String) -> Bool {
        if let explicit = spoofFeatureOverrides[key] {
            return explicit
        }
        return LCDefaultFeatureFlagEnabled(key)
    }

    /// Populates all coherent hardware, display, GPU, and OS fields from a verified catalog model.
    func applyHardwareSpec(_ spec: LCDeviceModelSpec, osVersionOverride: String? = nil) {
        spoofDeviceVariantId = spec.variantId
        spoofHardwareModel = spec.hwMachine
        spoofBoardModel = spec.hwModel
        spoofDeviceModel = spec.deviceModel
        if spoofDeviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            LCDeviceModelSpec.all.contains(where: { $0.marketingName == spoofDeviceName }) {
            spoofDeviceName = spec.marketingName
        }
        if spoofHostName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            spoofHostName == "D93AP" || spoofHostName == "localhost" {
            spoofHostName = spec.marketingName
                .replacingOccurrences(of: " ", with: "-")
                .replacingOccurrences(of: "\"", with: "")
                .replacingOccurrences(of: "(", with: "")
                .replacingOccurrences(of: ")", with: "")
        }
        spoofSystemName = spec.systemName

        let targetVersion = (osVersionOverride?.isEmpty == false ? osVersionOverride! : spoofSystemVersion)
        let currentMajor = Int(targetVersion.split(separator: ".").first ?? "") ?? 0
        let resolvedOSVersion: String
        if currentMajor < spec.minOSMajor || targetVersion.isEmpty {
            resolvedOSVersion = spec.defaultSystemVersion
        } else {
            resolvedOSVersion = targetVersion
        }
        spoofSystemVersion = resolvedOSVersion
        let resolvedMajor = Int(resolvedOSVersion.split(separator: ".").first ?? "") ?? max(spec.minOSMajor, 27)
        let darwinMajor = Int(LCExpectedDarwinMajorForOSMajor(Int32(resolvedMajor)))
        let darwinMinor = resolvedMajor >= 27 ? 2 : 0
        spoofKernelVersion = resolvedOSVersion == LCDeviceModelSpec.currentSystemVersion
            ? LCDeviceModelSpec.currentKernelVersion : "Darwin Kernel Version \(darwinMajor).\(darwinMinor).0"

        spoofCPUType = 16_777_228
        spoofCPUSubtype = 2
        spoofProcessorCount = spec.cpuCores
        spoofPhysicalMemory = Int64(spec.physicalMemoryGB) * 1_073_741_824

        spoofGPUName = spec.gpuName
        spoofGPUWorkingSetSize = Int64(spec.gpuWorkingSetGB) * 1_073_741_824
        spoofGraphicsSupportsRayTracing = spec.supportsRayTracing
        spoofGraphicsSupportsAllFamilies = false
        spoofWebGLVendor = "Apple Inc."
        spoofWebGLRenderer = "Apple GPU"

        spoofScreenWidth = spec.pixelWidth
        spoofScreenHeight = spec.pixelHeight
        spoofScreenScale = spec.scale
        spoofScreenNativeScale = spec.nativeScale
        spoofMaximumFramesPerSecond = spec.maxFPS
        spoofHorizontalSizeClass = spec.horizontalSizeClass
        spoofVerticalSizeClass = spec.verticalSizeClass
        spoofSafeAreaTop = spec.safeAreaTop
        spoofSafeAreaLeft = 0
        spoofSafeAreaBottom = spec.safeAreaBottom
        spoofSafeAreaRight = 0
    }

    /// Reads the latest runtime interception counters logged inside this container, if any.
    func loadTelemetrySnapshot() -> LCProfileRuntimeTelemetry? {
        let telemetryURL = containerURL.appendingPathComponent(".lc_profile_telemetry.plist")
        guard let data = try? Data(contentsOf: telemetryURL),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return nil
        }
        let updatedEpoch = (dict["updatedAt"] as? NSNumber)?.doubleValue
        return LCProfileRuntimeTelemetry(
            spoofProfileEnabled: dict["spoofProfileEnabled"] as? Bool ?? false,
            blockDeviceInfoReads: dict["blockDeviceInfoReads"] as? Bool ?? false,
            realHostMachine: dict["realHostMachine"] as? String ?? "",
            spoofedHardwareModel: dict["spoofedHardwareModel"] as? String ?? "",
            spoofedBoardModel: dict["spoofedBoardModel"] as? String ?? "",
            spoofedSystemVersion: dict["spoofedSystemVersion"] as? String ?? "",
            hardwareInterceptions: dict["hardwareInterceptions"] as? Int ?? 0,
            networkInterceptions: dict["networkInterceptions"] as? Int ?? 0,
            webkitInterceptions: dict["webkitInterceptions"] as? Int ?? 0,
            updatedAt: updatedEpoch.map { Date(timeIntervalSince1970: $0) }
        )
    }
    
    func toDict() -> [String : Any] {
        var ans : [String: Any] = [
            "folderName" : folderName,
            "name" : name
        ]
        if let storageBookMark {
            ans["bookmarkData"] = storageBookMark
        }
        return ans
    }
    
    static func allocateKeychainGroupId(excluding localContainers: [LCContainer] = []) -> Int {
        var counts: [Int: Int] = [:]
        let allApps = DataManager.shared.model.apps + DataManager.shared.model.hiddenApps
        for app in allApps {
            for container in app.uiContainers where container.keychainGroupId > 0 {
                counts[container.keychainGroupId, default: 0] += 1
            }
        }
        let localUsed = Set(localContainers.map(\.keychainGroupId).filter { $0 > 0 })
        for groupId in localUsed where counts[groupId] == nil {
            counts[groupId] = 1
        }

        // Reserve 0 exclusively for legacy containers; allocate new containers across 1..<keychainAccessGroupCount.
        let validRange = 1..<SharedModel.keychainAccessGroupCount
        let globallyFree = validRange.filter { counts[$0, default: 0] == 0 }
        if let picked = globallyFree.randomElement() {
            return picked
        }

        let locallyFree = validRange.filter { !localUsed.contains($0) }
        if !locallyFree.isEmpty {
            let minUsage = locallyFree.map { counts[$0, default: 0] }.min() ?? 0
            let leastUsed = locallyFree.filter { counts[$0, default: 0] == minUsage }
            if let picked = leastUsed.randomElement() {
                return picked
            }
        }
        return Int.random(in: validRange)
    }

    static func isKeychainGroupIdUnique(_ groupId: Int, forFolderName folderName: String) -> Bool {
        guard groupId > 0 else {
            return false
        }
        let allApps = DataManager.shared.model.apps + DataManager.shared.model.hiddenApps
        var otherOwners = 0
        for app in allApps {
            for container in app.uiContainers where container.keychainGroupId == groupId {
                if container.folderName != folderName {
                    otherOwners += 1
                }
            }
        }
        return otherOwners == 0
    }

    func makeLCContainerInfoPlist(appIdentifier : String, keychainGroupId : Int) {
        let isUniqueGroup = LCContainer.isKeychainGroupIdUnique(keychainGroupId, forFolderName: folderName)
        infoDict = [
            "appIdentifier" : appIdentifier,
            "name" : name,
            "keychainGroupId" : keychainGroupId,
            "strictWipeEntireKeychainGroup": isUniqueGroup,
            "isolateAppGroup" : isolateAppGroup,
            "isolateWebViewData": isolateWebViewData,
            "spoofIdentifierForVendor": spoofIdentifierForVendor,
            "strictTestMode": strictTestMode,
            "strictAutoWipeOnExit": strictAutoWipeOnExit,
            "blockDeviceInfoReads": blockDeviceInfoReads,
            "spoofProfileEnabled": spoofProfileEnabled,
            "rotateSpoofProfileOnLaunch": rotateSpoofProfileOnLaunch,
            "rotateOSMajorVersions": rotateOSMajorVersions,
            "rotateUsesRealDeviceTemplates": rotateUsesRealDeviceTemplates,
            "spoofIdentityCategoryEnabled": spoofIdentityCategoryEnabled,
            "spoofSystemCategoryEnabled": spoofSystemCategoryEnabled,
            "spoofDisplayCategoryEnabled": spoofDisplayCategoryEnabled,
            "spoofLocaleCategoryEnabled": spoofLocaleCategoryEnabled,
            "spoofBatteryCategoryEnabled": spoofBatteryCategoryEnabled,
            "spoofTelephonyCategoryEnabled": spoofTelephonyCategoryEnabled,
            "spoofNetworkHeadersCategoryEnabled": spoofNetworkHeadersCategoryEnabled,
            "spoofAccessibilityCategoryEnabled": spoofAccessibilityCategoryEnabled,
            "spoofStorageCategoryEnabled": spoofStorageCategoryEnabled,
            "spoofNetworkEnvironmentCategoryEnabled": spoofNetworkEnvironmentCategoryEnabled,
            "spoofAudioCategoryEnabled": spoofAudioCategoryEnabled,
            "spoofGraphicsCategoryEnabled": spoofGraphicsCategoryEnabled,
            "spoofWebViewCategoryEnabled": spoofWebViewCategoryEnabled,
            "spoofAppPrivacyCategoryEnabled": spoofAppPrivacyCategoryEnabled,
            "spoofSensorsAndUserDataCategoryEnabled": spoofSensorsAndUserDataCategoryEnabled
        ]
        if let spoofedIdentifier {
            infoDict!["spoofedIdentifierForVendor"] = spoofedIdentifier
        }
        if !spoofDeviceName.isEmpty {
            infoDict!["spoofDeviceName"] = spoofDeviceName
        }
        if !spoofDeviceModel.isEmpty {
            infoDict!["spoofDeviceModel"] = spoofDeviceModel
        }
        if !spoofSystemName.isEmpty {
            infoDict!["spoofSystemName"] = spoofSystemName
        }
        if !spoofSystemVersion.isEmpty {
            infoDict!["spoofSystemVersion"] = spoofSystemVersion
        }
        if !spoofLocaleIdentifier.isEmpty {
            infoDict!["spoofLocaleIdentifier"] = spoofLocaleIdentifier
        }
        if !spoofTimeZoneIdentifier.isEmpty {
            infoDict!["spoofTimeZoneIdentifier"] = spoofTimeZoneIdentifier
        }
        infoDict!["spoofBatteryLevel"] = spoofBatteryLevel
        infoDict!["spoofBatteryState"] = spoofBatteryState
        infoDict!["spoofLowPowerModeEnabled"] = spoofLowPowerModeEnabled
        if !spoofSubscriberIdentifier.isEmpty {
            infoDict!["spoofSubscriberIdentifier"] = spoofSubscriberIdentifier
        }
        if !spoofSubscriberCarrierTokenBase64.isEmpty {
            infoDict!["spoofSubscriberCarrierTokenBase64"] = spoofSubscriberCarrierTokenBase64
        }
        infoDict!["spoofSubscriberSIMInsertedEnabled"] = spoofSubscriberSIMInsertedEnabled
        infoDict!["spoofSubscriberSIMInserted"] = spoofSubscriberSIMInserted
        if !spoofRadioAccessTechnology.isEmpty {
            infoDict!["spoofRadioAccessTechnology"] = spoofRadioAccessTechnology
        }
        if !spoofDeviceVariantId.isEmpty {
            infoDict!["spoofDeviceVariantId"] = spoofDeviceVariantId
        }
        if !spoofHardwareModel.isEmpty {
            infoDict!["spoofHardwareModel"] = spoofHardwareModel
        }
        infoDict!["spoofStorageTotalCapacity"] = spoofStorageTotalCapacity
        infoDict!["spoofStorageAvailableCapacity"] = spoofStorageAvailableCapacity
        infoDict!["spoofGPUName"] = spoofGPUName
        infoDict!["spoofAudioOutputVolume"] = spoofAudioOutputVolume
        infoDict!["spoofAudioSampleRate"] = spoofAudioSampleRate
        infoDict!["spoofAudioOutputLatency"] = spoofAudioOutputLatency
        infoDict!["spoofAudioInputLatency"] = spoofAudioInputLatency
        infoDict!["spoofAudioOtherPlaying"] = spoofAudioOtherPlaying
        infoDict!["spoofAudioOutputChannels"] = spoofAudioOutputChannels
        infoDict!["spoofAudioInputChannels"] = spoofAudioInputChannels
        infoDict!["spoofGPUWorkingSetSize"] = spoofGPUWorkingSetSize
        infoDict!["spoofGraphicsSupportsRayTracing"] = spoofGraphicsSupportsRayTracing
        infoDict!["spoofGraphicsSupportsAllFamilies"] = spoofGraphicsSupportsAllFamilies
        infoDict!["spoofStorageVolumeName"] = spoofStorageVolumeName
        infoDict!["spoofStorageVolumeUUID"] = spoofStorageVolumeUUID
        infoDict!["spoofStorageFileCreationTime"] = spoofStorageFileCreationTime
        infoDict!["spoofStorageVolumeCreationTime"] = spoofStorageVolumeCreationTime
        infoDict!["spoofCustomUserAgent"] = spoofCustomUserAgent
        infoDict!["spoofWebGLVendor"] = spoofWebGLVendor
        infoDict!["spoofWebGLRenderer"] = spoofWebGLRenderer
        infoDict!["spoofWebCanvasSeed"] = spoofWebCanvasSeed
        infoDict!["spoofWebColorDepth"] = spoofWebColorDepth
        infoDict!["spoofFeatureOverrides"] = spoofFeatureOverrides
        infoDict!["spoofUserInterfaceStyle"] = spoofUserInterfaceStyle
        infoDict!["spoofAccessibilityContrast"] = spoofAccessibilityContrast
        infoDict!["spoofDisplayGamut"] = spoofDisplayGamut
        infoDict!["spoofHorizontalSizeClass"] = spoofHorizontalSizeClass
        infoDict!["spoofVerticalSizeClass"] = spoofVerticalSizeClass
        infoDict!["spoofPreferredContentSizeCategory"] = spoofPreferredContentSizeCategory
        infoDict!["spoofSafeAreaTop"] = spoofSafeAreaTop
        infoDict!["spoofSafeAreaLeft"] = spoofSafeAreaLeft
        infoDict!["spoofSafeAreaBottom"] = spoofSafeAreaBottom
        infoDict!["spoofSafeAreaRight"] = spoofSafeAreaRight
        writeSystemDisplayProfile(to: &infoDict!)
        
        do {
            let fm = FileManager.default
            if(!fm.fileExists(atPath: infoDictUrl.deletingLastPathComponent().path)) {
                try fm.createDirectory(at: infoDictUrl.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            
            let plistData = try PropertyListSerialization.data(fromPropertyList: infoDict as Any, format: .binary, options: 0)
            try plistData.write(to: infoDictUrl)
        } catch {
            
        }
    }
    
    func reloadInfoPlist() {
        infoDict = NSDictionary(contentsOf: infoDictUrl) as? [String : Any]
    }

    func loadName() {
        reloadInfoPlist()
        guard let infoDict else {
            return
        }
        applyPlistDictionary(infoDict, updateName: true)
    }

    private func applyPlistDictionary(_ dictionary: [String: Any], updateName: Bool) {
        if updateName {
            name = dictionary["name"] as? String ?? "ERROR"
        }
        isolateAppGroup = dictionary["isolateAppGroup"] as? Bool ?? false
        isolateWebViewData = dictionary["isolateWebViewData"] as? Bool ?? false
        spoofIdentifierForVendor = dictionary["spoofIdentifierForVendor"] as? Bool ?? false
        spoofedIdentifier = dictionary["spoofedIdentifierForVendor"] as? String
        strictTestMode = dictionary["strictTestMode"] as? Bool ?? false
        strictAutoWipeOnExit = dictionary["strictAutoWipeOnExit"] as? Bool ?? false
        blockDeviceInfoReads = dictionary["blockDeviceInfoReads"] as? Bool ?? false
        spoofProfileEnabled = dictionary["spoofProfileEnabled"] as? Bool ?? false
        loadSpoofCategorySettings(from: dictionary)
        spoofDeviceVariantId = dictionary["spoofDeviceVariantId"] as? String ?? ""
        spoofDeviceName = dictionary["spoofDeviceName"] as? String ?? ""
        spoofDeviceModel = dictionary["spoofDeviceModel"] as? String ?? ""
        spoofSystemName = dictionary["spoofSystemName"] as? String ?? ""
        spoofSystemVersion = dictionary["spoofSystemVersion"] as? String ?? ""
        spoofLocaleIdentifier = dictionary["spoofLocaleIdentifier"] as? String ?? ""
        spoofTimeZoneIdentifier = dictionary["spoofTimeZoneIdentifier"] as? String ?? ""
        spoofBatteryLevel = dictionary["spoofBatteryLevel"] as? Double ?? 0.8
        spoofBatteryState = dictionary["spoofBatteryState"] as? Int ?? 2
        spoofLowPowerModeEnabled = dictionary["spoofLowPowerModeEnabled"] as? Bool ?? false
        spoofSubscriberIdentifier = dictionary["spoofSubscriberIdentifier"] as? String ?? ""
        spoofSubscriberCarrierTokenBase64 = dictionary["spoofSubscriberCarrierTokenBase64"] as? String ?? ""
        spoofSubscriberSIMInsertedEnabled = dictionary["spoofSubscriberSIMInsertedEnabled"] as? Bool ?? false
        spoofSubscriberSIMInserted = dictionary["spoofSubscriberSIMInserted"] as? Bool ?? false
        spoofRadioAccessTechnology = dictionary["spoofRadioAccessTechnology"] as? String ?? ""
        spoofHardwareModel = dictionary["spoofHardwareModel"] as? String ?? ""
        loadSystemDisplayProfile(from: dictionary)
    }

    private func loadSystemDisplayProfile(from dictionary: [String: Any]) {
        spoofHostName = dictionary["spoofHostName"] as? String ?? ""
        spoofBoardModel = dictionary["spoofBoardModel"] as? String ?? ""
        spoofKernelVersion = dictionary["spoofKernelVersion"] as? String ?? LCDeviceModelSpec.currentKernelVersion
        spoofBootTime = dictionary["spoofBootTime"] as? Int64
            ?? Int64(Date().timeIntervalSince1970 - ProcessInfo.processInfo.systemUptime)
        spoofCPUType = dictionary["spoofCPUType"] as? Int ?? 16_777_228
        spoofCPUSubtype = dictionary["spoofCPUSubtype"] as? Int ?? 2
        spoofProcessorCount = dictionary["spoofProcessorCount"] as? Int ?? 6
        spoofPhysicalMemory = dictionary["spoofPhysicalMemory"] as? Int64 ?? 8_589_934_592
        spoofThermalState = dictionary["spoofThermalState"] as? Int ?? 0
        spoofScreenWidth = dictionary["spoofScreenWidth"] as? Double ?? 1206
        spoofScreenHeight = dictionary["spoofScreenHeight"] as? Double ?? 2622
        spoofScreenScale = dictionary["spoofScreenScale"] as? Double ?? 3
        spoofScreenNativeScale = dictionary["spoofScreenNativeScale"] as? Double ?? 3
        spoofMaximumFramesPerSecond = dictionary["spoofMaximumFramesPerSecond"] as? Int ?? 120
        spoofScreenBrightness = dictionary["spoofScreenBrightness"] as? Double ?? 0.5
        spoofStorageTotalCapacity = dictionary["spoofStorageTotalCapacity"] as? Int64 ?? 274_877_906_944
        spoofStorageAvailableCapacity = dictionary["spoofStorageAvailableCapacity"] as? Int64 ?? 137_438_953_472
        spoofGPUName = dictionary["spoofGPUName"] as? String ?? "Apple A19 Pro GPU"
        spoofAudioOutputVolume = dictionary["spoofAudioOutputVolume"] as? Double ?? 0.5
        spoofAudioSampleRate = dictionary["spoofAudioSampleRate"] as? Double ?? 48_000
        spoofAudioOutputLatency = dictionary["spoofAudioOutputLatency"] as? Double ?? 0.01
        spoofAudioInputLatency = dictionary["spoofAudioInputLatency"] as? Double ?? 0.01
        spoofAudioOtherPlaying = dictionary["spoofAudioOtherPlaying"] as? Bool ?? false
        spoofAudioOutputChannels = dictionary["spoofAudioOutputChannels"] as? Int ?? 2
        spoofAudioInputChannels = dictionary["spoofAudioInputChannels"] as? Int ?? 1
        spoofGPUWorkingSetSize = dictionary["spoofGPUWorkingSetSize"] as? Int64 ?? 6_442_450_944
        spoofGraphicsSupportsRayTracing = dictionary["spoofGraphicsSupportsRayTracing"] as? Bool ?? true
        spoofGraphicsSupportsAllFamilies = dictionary["spoofGraphicsSupportsAllFamilies"] as? Bool ?? false
        spoofStorageVolumeName = dictionary["spoofStorageVolumeName"] as? String ?? "Data"
        spoofStorageVolumeUUID = dictionary["spoofStorageVolumeUUID"] as? String ?? "00000000-0000-0000-0000-000000000000"
        spoofStorageFileCreationTime = dictionary["spoofStorageFileCreationTime"] as? Int64 ?? 1_735_689_600
        spoofStorageVolumeCreationTime = dictionary["spoofStorageVolumeCreationTime"] as? Int64 ?? 1_704_067_200
        spoofCustomUserAgent = dictionary["spoofCustomUserAgent"] as? String ?? ""
        spoofWebGLVendor = dictionary["spoofWebGLVendor"] as? String ?? "Apple Inc."
        spoofWebGLRenderer = dictionary["spoofWebGLRenderer"] as? String ?? "Apple GPU"
        if let seedStr = dictionary["spoofWebCanvasSeed"] as? String, !seedStr.isEmpty {
            spoofWebCanvasSeed = seedStr
        } else if let seedNum = dictionary["spoofWebCanvasSeed"] as? NSNumber {
            spoofWebCanvasSeed = String(format: "0x%08X", seedNum.uint32Value)
        } else {
            spoofWebCanvasSeed = LCContainer.defaultCanvasSeed(for: folderName)
        }
        spoofWebColorDepth = dictionary["spoofWebColorDepth"] as? Int ?? 24
        spoofFeatureOverrides = dictionary["spoofFeatureOverrides"] as? [String: Bool] ?? [:]
        spoofUserInterfaceStyle = dictionary["spoofUserInterfaceStyle"] as? Int ?? 0
        spoofAccessibilityContrast = dictionary["spoofAccessibilityContrast"] as? Int ?? 0
        spoofDisplayGamut = dictionary["spoofDisplayGamut"] as? Int ?? 2
        spoofHorizontalSizeClass = dictionary["spoofHorizontalSizeClass"] as? Int ?? 1
        spoofVerticalSizeClass = dictionary["spoofVerticalSizeClass"] as? Int ?? 2
        spoofPreferredContentSizeCategory = dictionary["spoofPreferredContentSizeCategory"] as? String ?? "UICTContentSizeCategoryL"
        spoofSafeAreaTop = dictionary["spoofSafeAreaTop"] as? Double ?? 62
        spoofSafeAreaLeft = dictionary["spoofSafeAreaLeft"] as? Double ?? 0
        spoofSafeAreaBottom = dictionary["spoofSafeAreaBottom"] as? Double ?? 34
        spoofSafeAreaRight = dictionary["spoofSafeAreaRight"] as? Double ?? 0
    }

    private func loadSpoofCategorySettings(from dictionary: [String: Any]) {
        rotateSpoofProfileOnLaunch = dictionary["rotateSpoofProfileOnLaunch"] as? Bool ?? false
        rotateOSMajorVersions = dictionary["rotateOSMajorVersions"] as? String ?? "18,26,27"
        rotateUsesRealDeviceTemplates = dictionary["rotateUsesRealDeviceTemplates"] as? Bool ?? true
        spoofIdentityCategoryEnabled = dictionary["spoofIdentityCategoryEnabled"] as? Bool ?? true
        spoofSystemCategoryEnabled = dictionary["spoofSystemCategoryEnabled"] as? Bool ?? true
        spoofDisplayCategoryEnabled = dictionary["spoofDisplayCategoryEnabled"] as? Bool ?? true
        spoofLocaleCategoryEnabled = dictionary["spoofLocaleCategoryEnabled"] as? Bool ?? true
        spoofBatteryCategoryEnabled = dictionary["spoofBatteryCategoryEnabled"] as? Bool ?? true
        spoofTelephonyCategoryEnabled = dictionary["spoofTelephonyCategoryEnabled"] as? Bool ?? true
        spoofNetworkHeadersCategoryEnabled = dictionary["spoofNetworkHeadersCategoryEnabled"] as? Bool ?? true
        spoofAccessibilityCategoryEnabled = dictionary["spoofAccessibilityCategoryEnabled"] as? Bool ?? true
        spoofStorageCategoryEnabled = dictionary["spoofStorageCategoryEnabled"] as? Bool ?? true
        spoofNetworkEnvironmentCategoryEnabled = dictionary["spoofNetworkEnvironmentCategoryEnabled"] as? Bool ?? true
        spoofAudioCategoryEnabled = dictionary["spoofAudioCategoryEnabled"] as? Bool ?? true
        spoofGraphicsCategoryEnabled = dictionary["spoofGraphicsCategoryEnabled"] as? Bool ?? true
        spoofWebViewCategoryEnabled = dictionary["spoofWebViewCategoryEnabled"] as? Bool ?? true
        spoofAppPrivacyCategoryEnabled = dictionary["spoofAppPrivacyCategoryEnabled"] as? Bool ?? true
        spoofSensorsAndUserDataCategoryEnabled = dictionary["spoofSensorsAndUserDataCategoryEnabled"] as? Bool ?? false
    }

    private func writeSystemDisplayProfile(to dictionary: inout [String: Any]) {
        if !spoofHostName.isEmpty { dictionary["spoofHostName"] = spoofHostName }
        if !spoofBoardModel.isEmpty { dictionary["spoofBoardModel"] = spoofBoardModel }
        if !spoofKernelVersion.isEmpty { dictionary["spoofKernelVersion"] = spoofKernelVersion }
        if spoofBootTime > 0 { dictionary["spoofBootTime"] = spoofBootTime }
        if spoofCPUType > 0 { dictionary["spoofCPUType"] = spoofCPUType }
        if spoofCPUSubtype >= 0 { dictionary["spoofCPUSubtype"] = spoofCPUSubtype }
        if spoofProcessorCount > 0 { dictionary["spoofProcessorCount"] = spoofProcessorCount }
        if spoofPhysicalMemory > 0 { dictionary["spoofPhysicalMemory"] = spoofPhysicalMemory }
        if spoofThermalState >= 0 { dictionary["spoofThermalState"] = spoofThermalState }
        if spoofScreenWidth > 0 { dictionary["spoofScreenWidth"] = spoofScreenWidth }
        if spoofScreenHeight > 0 { dictionary["spoofScreenHeight"] = spoofScreenHeight }
        if spoofScreenScale > 0 { dictionary["spoofScreenScale"] = spoofScreenScale }
        if spoofScreenNativeScale > 0 { dictionary["spoofScreenNativeScale"] = spoofScreenNativeScale }
        if spoofMaximumFramesPerSecond > 0 { dictionary["spoofMaximumFramesPerSecond"] = spoofMaximumFramesPerSecond }
        if spoofScreenBrightness >= 0 { dictionary["spoofScreenBrightness"] = spoofScreenBrightness }
    }
    
    nonisolated static func defaultCanvasSeed(for key: String) -> String {
        var hash: UInt32 = 2166136261
        for byte in key.utf8 {
            hash ^= UInt32(byte)
            hash &*= 16777619
        }
        if hash == 0 { hash = 0xA53F91C2 }
        return String(format: "0x%08X", hash)
    }

    nonisolated static func == (lhs: LCContainer, rhs: LCContainer) -> Bool {
        return lhs === rhs
    }
    
    nonisolated func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(self))
    }
}

@MainActor
extension LCAppInfo {
    var containers : [LCContainer] {
        get {
            if self is BuiltInSideStoreAppInfo {
                let container = LCContainer(folderName: "", name: "SideStore", isShared: false)
                container.resolvedContainerURL = LCPath.docPath.appendingPathComponent("SideStore")
                return [container]
            }
            
            var upgrade = false
            // upgrade
            if let oldDataUUID = dataUUID, containerInfo == nil {
                containerInfo = [[
                    "folderName": oldDataUUID,
                    "name": oldDataUUID
                ]]
                upgrade = true
            }
            let dictArr = containerInfo as? [[String : Any]] ?? []
            return dictArr.map{ dict in
                let ans = LCContainer(infoDict: dict, isShared: isShared)
                if upgrade {
                    ans.makeLCContainerInfoPlist(
                        appIdentifier: bundleIdentifier()!,
                        keychainGroupId: LCContainer.allocateKeychainGroupId()
                    )
                }
                return ans
            }
        }
        set {
            containerInfo = newValue.map { container in
                return container.toDict()
            }
        }
    }

}
