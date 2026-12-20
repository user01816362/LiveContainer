//
//  LCPlistEntrySheets.swift
//  LiveContainerSwiftUI
//

import SwiftUI

struct LCPlistEntryEditorSheet: View {
    @Environment(\.dismiss) private var dismiss

    let allowKeyRename: Bool
    let existingSiblingKeys: Set<String>
    let onCommit: (String, LCPlistValue) -> Void

    @State private var keyName: String
    @State private var selectedType: LCPlistValueType
    @State private var stringValue = ""
    @State private var intValueText = "0"
    @State private var realValueText = "0.0"
    @State private var boolValue = false
    @State private var dateValue = Date()
    @State private var dataBase64Text = ""

    init(
        initialKey: String,
        initialValue: LCPlistValue,
        allowKeyRename: Bool,
        existingSiblingKeys: Set<String>,
        onCommit: @escaping (String, LCPlistValue) -> Void
    ) {
        self.allowKeyRename = allowKeyRename
        self.existingSiblingKeys = existingSiblingKeys
        self.onCommit = onCommit
        _keyName = State(initialValue: initialKey)
        _selectedType = State(initialValue: initialValue.type)
        switch initialValue {
        case .string(let s):
            _stringValue = State(initialValue: s)
        case .integer(let i):
            _intValueText = State(initialValue: String(i))
            _stringValue = State(initialValue: String(i))
        case .real(let r):
            _realValueText = State(initialValue: String(r))
            _stringValue = State(initialValue: String(r))
        case .boolean(let b):
            _boolValue = State(initialValue: b)
        case .date(let d):
            _dateValue = State(initialValue: d)
        case .data(let data):
            _dataBase64Text = State(initialValue: data.base64EncodedString())
        case .array, .dictionary:
            break
        }
    }

    private var trimmedKey: String {
        keyName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var validationError: String? {
        if allowKeyRename {
            if trimmedKey.isEmpty {
                return "Key name cannot be empty."
            }
            if existingSiblingKeys.contains(trimmedKey) {
                return "Another entry already uses key \"\(trimmedKey)\"."
            }
        }
        switch selectedType {
        case .integer:
            if Int64(intValueText.trimmingCharacters(in: .whitespacesAndNewlines)) == nil {
                return "Enter a valid 64-bit integer."
            }
        case .real:
            if Double(realValueText.trimmingCharacters(in: .whitespacesAndNewlines)) == nil {
                return "Enter a valid decimal number."
            }
        case .data:
            let cleaned = dataBase64Text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty && Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters) == nil {
                return "Enter valid Base64 data."
            }
        default:
            break
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                if allowKeyRename {
                    Section("Key") {
                        TextField("Key name", text: $keyName)
                            .font(.system(.body, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                Section("Type") {
                    Picker("Value Type", selection: $selectedType) {
                        ForEach(LCPlistValueType.allCases) { type in
                            Text(type.fullLabel).tag(type)
                        }
                    }
                    .onChange(of: selectedType) { oldType, newType in
                        convertState(from: oldType, to: newType)
                    }
                }

                Section("Value") {
                    valueInputView
                }

                if let validationError {
                    Section {
                        Text(validationError)
                            .font(.caption)
                            .foregroundStyle(Color.red)
                    }
                }
            }
            .navigationTitle(allowKeyRename ? "Edit Entry" : "Edit \(keyName)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("lc.common.cancel".loc) {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        onCommit(trimmedKey, buildValue())
                        dismiss()
                    }
                    .disabled(validationError != nil)
                }
            }
        }
    }

    @ViewBuilder
    private var valueInputView: some View {
        switch selectedType {
        case .string:
            TextEditor(text: $stringValue)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 110)
        case .integer:
            TextField("Integer", text: $intValueText)
                .font(.system(.body, design: .monospaced))
                .keyboardType(.numbersAndPunctuation)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        case .real:
            TextField("Decimal number", text: $realValueText)
                .font(.system(.body, design: .monospaced))
                .keyboardType(.decimalPad)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        case .boolean:
            Toggle(boolValue ? "YES (true)" : "NO (false)", isOn: $boolValue)
        case .date:
            DatePicker("Date", selection: $dateValue)
        case .data:
            VStack(alignment: .leading, spacing: 6) {
                Text("Base64 Payload")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
                TextEditor(text: $dataBase64Text)
                    .font(.system(size: 12, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .frame(minHeight: 110)
            }
        case .array:
            Text("Converts this value into an empty Array ([]) that you can open and populate.")
                .font(.caption)
                .foregroundStyle(Color.secondary)
        case .dictionary:
            Text("Converts this value into an empty Dictionary ({}) that you can open and populate.")
                .font(.caption)
                .foregroundStyle(Color.secondary)
        }
    }

    private func convertState(from oldType: LCPlistValueType, to newType: LCPlistValueType) {
        let currentValue: LCPlistValue
        switch oldType {
        case .string:
            currentValue = .string(stringValue)
        case .integer:
            currentValue = .integer(Int64(intValueText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0)
        case .real:
            currentValue = .real(Double(realValueText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0.0)
        case .boolean:
            currentValue = .boolean(boolValue)
        case .date:
            currentValue = .date(dateValue)
        case .data:
            let cleaned = dataBase64Text.trimmingCharacters(in: .whitespacesAndNewlines)
            currentValue = .data(Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters) ?? Data())
        case .array:
            currentValue = .array([])
        case .dictionary:
            currentValue = .dictionary([:])
        }

        let converted = currentValue.converted(to: newType)
        switch converted {
        case .string(let s):
            stringValue = s
        case .integer(let i):
            intValueText = String(i)
        case .real(let r):
            realValueText = String(r)
        case .boolean(let b):
            boolValue = b
        case .date(let d):
            dateValue = d
        case .data(let data):
            dataBase64Text = data.base64EncodedString()
        case .array, .dictionary:
            break
        }
    }

    private func buildValue() -> LCPlistValue {
        switch selectedType {
        case .string:
            return .string(stringValue)
        case .integer:
            return .integer(Int64(intValueText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0)
        case .real:
            return .real(Double(realValueText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0.0)
        case .boolean:
            return .boolean(boolValue)
        case .date:
            return .date(dateValue)
        case .data:
            let cleaned = dataBase64Text.trimmingCharacters(in: .whitespacesAndNewlines)
            return .data(Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters) ?? Data())
        case .array:
            return .array([])
        case .dictionary:
            return .dictionary([:])
        }
    }
}

struct LCPlistAddKeySheet: View {
    @Environment(\.dismiss) private var dismiss

    let existingKeys: Set<String>
    let showPresets: Bool
    let onAdd: (String, LCPlistValue) -> Void

    @State private var keyName = ""
    @State private var selectedType: LCPlistValueType = .string
    @State private var stringValue = ""
    @State private var boolValue = true
    @State private var numberText = "0"
    @State private var overrideValue: LCPlistValue?

    private var trimmedKey: String {
        keyName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var validationError: String? {
        if trimmedKey.isEmpty {
            return "Enter a key name."
        }
        if existingKeys.contains(trimmedKey) {
            return "\"\(trimmedKey)\" already exists."
        }
        if overrideValue == nil {
            if selectedType == .integer && Int64(numberText.trimmingCharacters(in: .whitespacesAndNewlines)) == nil {
                return "Enter a valid integer."
            }
            if selectedType == .real && Double(numberText.trimmingCharacters(in: .whitespacesAndNewlines)) == nil {
                return "Enter a valid decimal number."
            }
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("New Key") {
                    TextField("Info.plist key", text: Binding(
                        get: { keyName },
                        set: {
                            keyName = $0
                            overrideValue = nil
                        }
                    ))
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                    Picker("Type", selection: Binding(
                        get: { selectedType },
                        set: {
                            selectedType = $0
                            overrideValue = nil
                        }
                    )) {
                        ForEach(LCPlistValueType.allCases) { type in
                            Text(type.fullLabel).tag(type)
                        }
                    }

                    if overrideValue == nil {
                        switch selectedType {
                        case .string:
                            TextField("String value", text: $stringValue)
                                .font(.system(.body, design: .monospaced))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        case .boolean:
                            Toggle(boolValue ? "YES (true)" : "NO (false)", isOn: $boolValue)
                        case .integer, .real:
                            TextField("Numeric value", text: $numberText)
                                .font(.system(.body, design: .monospaced))
                                .keyboardType(.numbersAndPunctuation)
                        default:
                            Text("Created as an empty \(selectedType.fullLabel).")
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                        }
                    } else if let overrideValue {
                        LabeledContent("Preset Value", value: overrideValue.summaryText)
                    }
                }

                if let validationError {
                    Section {
                        Text(validationError)
                            .font(.caption)
                            .foregroundStyle(Color.red)
                    }
                }

                if showPresets {
                    let availablePresets = LCPlistKeyPreset.commonInfoPlistKeys.filter { !existingKeys.contains($0.key) }
                    if !availablePresets.isEmpty {
                        Section("Common Info.plist Presets") {
                            ForEach(availablePresets) { preset in
                                Button {
                                    keyName = preset.key
                                    selectedType = preset.defaultValue.type
                                    switch preset.defaultValue {
                                    case .string(let s):
                                        stringValue = s
                                        overrideValue = nil
                                    case .boolean(let b):
                                        boolValue = b
                                        overrideValue = nil
                                    default:
                                        overrideValue = preset.defaultValue
                                    }
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack {
                                            Text(preset.key)
                                                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                                .foregroundStyle(Color.primary)
                                            Spacer()
                                            Text(preset.defaultValue.type.shortLabel)
                                                .font(.caption2.weight(.bold))
                                                .foregroundStyle(preset.defaultValue.type.badgeColor)
                                        }
                                        Text(preset.title)
                                            .font(.caption)
                                            .foregroundStyle(Color.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Add Info.plist Key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("lc.common.cancel".loc) {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        onAdd(trimmedKey, makeValue())
                        dismiss()
                    }
                    .disabled(validationError != nil)
                }
            }
        }
    }

    private func makeValue() -> LCPlistValue {
        if let overrideValue {
            return overrideValue
        }
        switch selectedType {
        case .string:
            return .string(stringValue)
        case .boolean:
            return .boolean(boolValue)
        case .integer:
            return .integer(Int64(numberText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0)
        case .real:
            return .real(Double(numberText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0.0)
        default:
            return selectedType.defaultValue
        }
    }
}

struct LCPlistAddArrayItemSheet: View {
    @Environment(\.dismiss) private var dismiss

    let onAdd: (LCPlistValue) -> Void

    @State private var selectedType: LCPlistValueType = .string
    @State private var stringValue = ""
    @State private var numberText = "0"
    @State private var boolValue = true

    var body: some View {
        NavigationStack {
            Form {
                Picker("Type", selection: $selectedType) {
                    ForEach(LCPlistValueType.allCases) { type in
                        Text(type.fullLabel).tag(type)
                    }
                }

                switch selectedType {
                case .string:
                    TextField("Value", text: $stringValue)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                case .boolean:
                    Toggle(boolValue ? "YES (true)" : "NO (false)", isOn: $boolValue)
                case .integer, .real:
                    TextField("Numeric value", text: $numberText)
                        .font(.system(.body, design: .monospaced))
                        .keyboardType(.numbersAndPunctuation)
                default:
                    Text("Appends an empty \(selectedType.fullLabel).")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
            }
            .navigationTitle("Add Array Item")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("lc.common.cancel".loc) {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        onAdd(makeValue())
                        dismiss()
                    }
                }
            }
        }
    }

    private func makeValue() -> LCPlistValue {
        switch selectedType {
        case .string:
            return .string(stringValue)
        case .boolean:
            return .boolean(boolValue)
        case .integer:
            return .integer(Int64(numberText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0)
        case .real:
            return .real(Double(numberText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0.0)
        default:
            return selectedType.defaultValue
        }
    }
}
