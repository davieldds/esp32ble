import CoreBluetooth
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

@main
struct ESP32BLE: App {
    @State private var bluetooth = Bluetooth()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            DeviceList(bluetooth: bluetooth)
                .onChange(of: scenePhase, initial: true) { _, phase in
                    bluetooth.setVisible(phase != .background, foreground: phase == .active)
                }
        }
    }
}

private struct DeviceList: View {
    let bluetooth: Bluetooth
    @State private var pairing: Device?
    @State private var route: Device?

    var body: some View {
        NavigationStack {
            List {
                if bluetooth.devices.isEmpty {
                    ContentUnavailableView(
                        bluetooth.state == .poweredOn ? "No Devices Found" : "Bluetooth Unavailable",
                        systemImage: "antenna.radiowaves.left.and.right",
                        description: Text(bluetooth.state == .poweredOn
                                          ? "Pair a device in Settings → Bluetooth."
                                          : "Turn on Bluetooth and allow ESP32BLE to use it in Settings.")
                    )
                }
                ForEach(bluetooth.devices) { device in
                    Button {
                        if bluetooth.isSaved(device) { open(device) }
                        else { pairing = device }
                    } label: {
                        let nearby = bluetooth.nearby[device.id] != nil
                        Label {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(device.name).foregroundStyle(.primary)
                                Text(nearby ? (bluetooth.isSaved(device) ? "Available" : "Pair in Settings first")
                                     : "Unavailable")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: nearby ? "antenna.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash")
                                .foregroundStyle(nearby ? Color.accentColor : Color.secondary)
                        }
                    }
                    .swipeActions(allowsFullSwipe: false) {
                        if bluetooth.isSaved(device) {
                            Button("Remove", systemImage: "trash", role: .destructive) {
                                bluetooth.remove(device)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Devices")
            .navigationDestination(item: Binding(
                get: { route },
                set: { device in
                    if device == nil, route != nil { bluetooth.close() }
                    route = device
                }
            )) { device in
                DeviceScreen(bluetooth: bluetooth, name: device.name)
            }
            .confirmationDialog("Pair in Settings", isPresented: Binding(
                get: { pairing != nil },
                set: { if !$0 { pairing = nil } }
            ), presenting: pairing) { device in
                Button("I’ve paired this device") { open(device) }
                Button("Cancel", role: .cancel) {}
            } message: { device in
                Text("Pair \(device.name) in Settings → Bluetooth before connecting.")
            }
        }
    }

    private func open(_ device: Device) {
        bluetooth.select(device)
        route = device
    }
}

private struct DeviceScreen: View {
    let bluetooth: Bluetooth
    let name: String
    @State private var selection = ""
    @State private var recenterRequest = 0

    private var selectedTab: DeviceTab? {
        guard let tabs = bluetooth.descriptor?.tabs else { return nil }
        return tabs.first { $0.id == selection } ?? tabs.first
    }

    @ViewBuilder var body: some View {
        let message = bluetooth.messages.first
        let isMap = selectedTab?.map != nil
        DeviceMessageLayer(message: message, hasTabBar: selectedTab != nil,
                           dismiss: { bluetooth.dismissMessage($0) }, content: deviceContent)
            .navigationTitle(isMap ? "" : (bluetooth.descriptor?.name ?? name))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { deviceToolbar(isMap: isMap) }
            .task(id: message?.id) {
                guard let message else { return }
                AccessibilityNotification.Announcement(
                    "\(message.severity.rawValue.capitalized): \(message.text)"
                ).post()
                guard message.automatic else { return }
                do { try await Task.sleep(for: .seconds(4)) }
                catch { return }
                bluetooth.dismissMessage(message.id)
            }
    }

    @ToolbarContentBuilder
    private func deviceToolbar(isMap: Bool) -> some ToolbarContent {
        let hasEdits = !bluetooth.edits.isEmpty && bluetooth.descriptor != nil
        if hasEdits {
            ToolbarItem(placement: .primaryAction) {
                Button("Save") { Task { await bluetooth.save() } }
                    .disabled(bluetooth.busy || !bluetooth.ready || !bluetooth.stateSynchronized || !validDraft)
                    .accessibilityHint("Saves pending settings from all tabs")
            }
        }
        if isMap {
            #if os(iOS)
            if hasEdits { ToolbarSpacer(.fixed, placement: .topBarTrailing) }
            ToolbarItem(placement: .topBarTrailing) { recenterButton }
            #else
            ToolbarItem(placement: .primaryAction) { recenterButton }
            #endif
        }
    }

    private var recenterButton: some View {
        Button {
            recenterRequest += 1
        } label: {
            Image(systemName: "location")
                .foregroundStyle(.primary)
        }
        .accessibilityLabel("Center on My Location")
    }

    @ViewBuilder private var deviceContent: some View {
        if let problem = bluetooth.problem {
            ContentUnavailableView("Unable to Open Device", systemImage: "exclamationmark.circle",
                                   description: Text(problem))
        } else if let descriptor = bluetooth.descriptor, let selected = selectedTab?.id {
            TabView(selection: Binding(get: { selected }, set: { selection = $0 })) {
                ForEach(descriptor.tabs) { tab in
                    Tab(tab.label, systemImage: deviceSymbol(tab.symbol, fallback: tab.map == nil ? "list.bullet" : "map"),
                        value: tab.id) {
                        if let map = tab.map {
                            DeviceMap(bluetooth: bluetooth, tab: tab, definition: map,
                                      selected: selected == tab.id, recenterRequest: recenterRequest)
                        } else {
                            ContentTab(bluetooth: bluetooth, tab: tab, selected: selected == tab.id,
                                       omissions: descriptor.omissions)
                        }
                    }
                }
            }
        } else {
            VStack(spacing: 12) {
                ProgressView()
                Text(bluetooth.connectionStatus)
                if let failure = bluetooth.connectionFailure {
                    Text(failure).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.center)
            .padding()
        }
    }

    private var validDraft: Bool {
        guard let items = bluetooth.descriptor?.items else { return false }
        return !items.contains { fieldError($0, bluetooth: bluetooth) != nil }
    }
}

private struct DeviceMessageLayer<Content: View>: View {
    let message: OverlayMessage?
    let hasTabBar: Bool
    let dismiss: (UUID) -> Void
    let content: Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .bottom) {
            content.frame(maxWidth: .infinity, maxHeight: .infinity)

            ZStack {
                if let message {
                    MessageOverlay(message: message) { dismiss(message.id) }
                        .id(message.id)
                        .transition(reduceMotion ? .opacity : .offset(y: 12).combined(with: .opacity))
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, hasTabBar ? 76 : 12)
            .animation(.easeInOut(duration: reduceMotion ? 0.15 : 0.25), value: message?.id)
            .zIndex(1)
        }
    }
}

private struct MessageOverlay: View {
    let message: OverlayMessage
    let dismiss: () -> Void

    private var style: (symbol: String, label: String, color: Color) {
        switch message.severity {
        case .success: ("checkmark.circle.fill", "Success", .green)
        case .info: ("info.circle.fill", "Information", .blue)
        case .warning: ("exclamationmark.triangle.fill", "Warning", .orange)
        case .error: ("exclamationmark.circle.fill", "Error", .red)
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: style.symbol)
                    .font(.body)
                    .foregroundStyle(style.color)
                    .accessibilityHidden(true)
                Text(message.text)
                    .font(.subheadline.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(style.label): \(message.text)")
            .allowsHitTesting(false)

            if !message.automatic {
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .background(.primary.opacity(0.07), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss message")
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, message.automatic ? 16 : 4)
        .padding(.vertical, message.automatic ? 12 : 4)
        .frame(maxWidth: 310)
        .fixedSize(horizontal: false, vertical: true)
        .background {
            Color.clear
                .glassEffect(.regular, in: .rect(cornerRadius: 22))
                .allowsHitTesting(false)
        }
    }
}

private struct ContentTab: View {
    let bluetooth: Bluetooth
    let tab: DeviceTab
    let selected: Bool
    let omissions: Int
    @Environment(\.scenePhase) private var scenePhase
    @State private var expanded: Set<String> = []

    var body: some View {
        Form {
            if omissions > 0 {
                Section {
                    Label("Some optional content can’t be displayed.", systemImage: "info.circle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(tab.groups ?? []) { group in
                if bluetooth.elementStates[group.id]?.visible != false {
                    Section(group.label) {
                        fields(group.items ?? [])
                        ForEach(group.subsections ?? []) { section in
                            if bluetooth.elementStates[section.id]?.visible != false {
                                subsection(section)
                                    .disabled(bluetooth.elementStates[section.id]?.enabled == false)
                            }
                        }
                    }
                    .disabled(bluetooth.elementStates[group.id]?.enabled == false)
                }
            }
        }
        .refreshable { if selected { await bluetooth.refresh() } }
        .task(id: PollKey(generation: bluetooth.generation, active: active,
                          statusIDs: visibleStatuses.map(\.id))) {
            guard active, !visibleStatuses.isEmpty else { return }
            let interval = visibleStatuses.compactMap(\.refreshIntervalMs).min()
            repeat {
                while bluetooth.busy {
                    do { try await Task.sleep(for: .milliseconds(50)) }
                    catch { return }
                }
                guard !Task.isCancelled else { return }
                await bluetooth.refresh()
                guard let interval else { return }
                do { try await Task.sleep(for: .milliseconds(interval)) }
                catch { return }
            } while !Task.isCancelled
        }
    }

    private var active: Bool { selected && bluetooth.ready && scenePhase == .active }

    private var visibleStatuses: [Item] {
        (tab.groups ?? []).filter { bluetooth.elementStates[$0.id]?.visible != false }.flatMap { group in
            let nested = (group.subsections ?? []).filter {
                bluetooth.elementStates[$0.id]?.visible != false && ($0.collapsible != true || expanded.contains($0.id))
            }.flatMap(\.items)
            return ((group.items ?? []) + nested).filter {
                $0.kind == "status" || $0.kind == "live"
            }.filter { $0.valid && $0.isSupported && bluetooth.elementStates[$0.id]?.visible != false }
        }
    }

    private struct PollKey: Equatable {
        let generation: Int
        let active: Bool
        let statusIDs: [String]
    }

    @ViewBuilder private func subsection(_ section: Subsection) -> some View {
        if section.collapsible == true {
            DisclosureGroup(section.label, isExpanded: Binding(
                get: { expanded.contains(section.id) },
                set: { if $0 { expanded.insert(section.id) } else { expanded.remove(section.id) } }
            )) {
                fields(section.items)
            }
        } else {
            Text(section.label).font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
            fields(section.items)
        }
    }

    private func fields(_ items: [Item]) -> some View {
        ForEach(items.filter { $0.isSupported && $0.valid && bluetooth.elementStates[$0.id]?.visible != false }) { item in
            ElementRow(bluetooth: bluetooth, item: item, selected: active)
        }
    }
}

private struct ElementRow: View {
    let bluetooth: Bluetooth
    let item: Item
    let selected: Bool

    private var canEdit: Bool { bluetooth.isAvailable(item.id) && !bluetooth.busy }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch item.kind {
            case "status":
                status
            case "setting", "live":
                editor.disabled(!canEdit)
            case "action" where item.inputs?.isEmpty == false:
                ActionInputForm(bluetooth: bluetooth, item: item, canSubmit: canEdit)
            case "action":
                Button {
                    Task { await bluetooth.invoke(item.label, parameters: ActionParameters(action: item.id)) }
                } label: {
                    Label(item.label, systemImage: deviceSymbol(item.symbol, fallback: "play.circle"))
                        .foregroundStyle(bluetooth.isAvailable(item.id) ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .disabled(!canEdit)
            case "chart":
                HistoryChart(bluetooth: bluetooth, item: item, selected: selected)
            default:
                EmptyView()
            }
            if item.inputs?.isEmpty != false, let help = item.help {
                Text(help).font(.footnote).foregroundStyle(.secondary)
            }
            if let error = fieldError(item, bluetooth: bluetooth) ?? bluetooth.fields[item.id] {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder private var status: some View {
        let value = bluetooth.values[item.id] ?? .null
        let label = display(value, unit: item.unit)
        switch item.type {
        case "metric":
            VStack(alignment: .leading, spacing: 4) {
                Text(item.label)
                Text(label).font(.title2.monospacedDigit())
            }
            .accessibilityElement(children: .combine)
        case "badge":
            LabeledContent(item.label) {
                Label(label, systemImage: deviceSymbol(item.symbol, fallback: "circle.fill"))
                    .foregroundStyle(emphasisColor(item.emphasis))
            }
        case "gauge":
            if let number = value.number, let range = item.range {
                Gauge(value: clamped(number, to: range), in: range) {
                    Text(item.label)
                } currentValueLabel: {
                    Text(label)
                } minimumValueLabel: {
                    Text(range.lowerBound.formatted())
                } maximumValueLabel: {
                    Text(range.upperBound.formatted())
                }
                .tint(emphasisColor(item.emphasis))
            } else { LabeledContent(item.label, value: label) }
        case "progress":
            if let number = value.number, let range = item.range {
                ProgressView(value: clamped(number, to: range) - range.lowerBound,
                             total: range.upperBound - range.lowerBound) {
                    Text(item.label)
                } currentValueLabel: {
                    Text(label)
                }
                .tint(emphasisColor(item.emphasis))
            } else { LabeledContent(item.label, value: label) }
        default:
            LabeledContent(item.label, value: label)
        }
        if bluetooth.stale.contains(item.id), value != .null {
            Label("Out of date", systemImage: "clock").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var value: Value { bluetooth.edits[item.id] ?? bluetooth.configuration?.values[item.id] ?? .null }

    @ViewBuilder private var editor: some View {
        switch item.type {
        case "slider":
            if let range = item.range {
                let stored = item.kind == "live" ? bluetooth.values[item.id] : value
                if let number = stored?.number {
                    DeviceSlider(item: item, range: range, value: number) { number in
                        let next = item.numericValue(number)
                        if item.kind == "live" { Task { await bluetooth.setLive(item, value: next) } }
                        else { bluetooth.updateDraft(next, for: item) }
                    } draft: { number in
                        if item.kind != "live" { bluetooth.updateDraft(item.numericValue(number), for: item) }
                    }
                } else { LabeledContent(item.label, value: "Unavailable") }
            }
        case "stepper":
            if let range = item.range, let step = item.step, let number = value.number {
                Stepper {
                    LabeledContent(item.label, value: display(value, unit: item.unit))
                } onIncrement: {
                    bluetooth.updateDraft(item.numericValue(clamped(number + step, to: range)), for: item)
                } onDecrement: {
                    bluetooth.updateDraft(item.numericValue(clamped(number - step, to: range)), for: item)
                }
            } else { LabeledContent(item.label, value: "Unavailable") }
        case "toggle" where item.kind == "live":
            if case let .toggle(isOn) = bluetooth.values[item.id] {
                Toggle(item.label, isOn: Binding(get: { isOn }, set: { next in
                    Task { await bluetooth.setLive(item, value: .toggle(next)) }
                }))
            } else {
                LabeledContent(item.label, value: "Unavailable")
            }
        case "toggle":
            Toggle(item.label, isOn: Binding(get: { value == .toggle(true) },
                                             set: { bluetooth.updateDraft(.toggle($0), for: item) }))
        case "choice":
            let choices = item.choices ?? []
            let live = item.kind == "live"
            let current = live ? bluetooth.values[item.id] ?? .null : value
            if live && !choices.contains(current) {
                LabeledContent(item.label, value: "Unavailable")
            } else {
                Picker(item.label, selection: Binding(get: { current }, set: { next in
                    if live {
                        guard next != current else { return }
                        Task { await bluetooth.setLive(item, value: next) }
                    } else {
                        bluetooth.updateDraft(next, for: item)
                    }
                })) {
                    if !choices.contains(current) { Text("Select…").tag(current) }
                    ForEach(choices, id: \.self) { choice in
                        Text(display(choice, unit: item.unit)).tag(choice)
                    }
                }
            }
        case "integer", "decimal":
            LabeledContent(item.label) {
                HStack(spacing: 4) {
                    TextField(item.label, text: Binding(
                        get: { bluetooth.numericInput[item.id] ?? numericText(value) },
                        set: { bluetooth.updateNumericInput($0, value: parseNumber($0, integer: item.type == "integer"), for: item) }
                    ))
                    .multilineTextAlignment(.trailing)
                    .autocorrectionDisabled()
                    if let unit = item.unit { Text(unit).foregroundStyle(.secondary) }
                }
            }
        case "multiline":
            Text(item.label)
            TextField(item.label, text: textBinding, axis: .vertical)
                .lineLimit(3...8)
                .autocorrectionDisabled()
        case "text":
            LabeledContent(item.label) {
                TextField(item.label, text: textBinding)
                    .multilineTextAlignment(.trailing)
                    .autocorrectionDisabled()
            }
        default:
            EmptyView()
        }
    }

    private var textBinding: Binding<String> {
        Binding(
            get: { if case .text(let text) = value { return text }; return "" },
            set: { bluetooth.updateDraft(.text($0), for: item) }
        )
    }
}

private struct ActionInputForm: View {
    let bluetooth: Bluetooth
    let item: Item
    let canSubmit: Bool

    @State private var draft: [String: String] = [:]
    @State private var errors: [String: String] = [:]
    @FocusState private var focusedInput: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(item.inputs ?? []) { input in
                VStack(alignment: .leading, spacing: 4) {
                    TextField(input.label, text: binding(for: input), axis: input.type == "multiline" ? .vertical : .horizontal)
                        .focused($focusedInput, equals: input.id)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .disabled(!canSubmit)
                    if let error = errors[input.id] {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    }
                }
            }

            Button {
                submit()
            } label: {
                Label(item.label, systemImage: deviceSymbol(item.symbol, fallback: "play.circle"))
                    .foregroundStyle(bluetooth.isAvailable(item.id) ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .disabled(!canSubmit)
        }
    }

    private func binding(for input: ActionInput) -> Binding<String> {
        Binding(get: { draft[input.id] ?? "" }, set: {
            draft[input.id] = $0
            errors[input.id] = nil
        })
    }

    private func submit() {
        let inputs = item.inputs ?? []
        let invalid = inputs.compactMap { input in
            input.validationError(for: draft[input.id] ?? "").map { (input.id, $0) }
        }
        errors = Dictionary(uniqueKeysWithValues: invalid)
        if let first = invalid.first {
            focusedInput = first.0
            return
        }

        let submitted = draft.filter { !$0.value.isEmpty }
        focusedInput = nil
        let session = bluetooth.generation
        Task {
            let outcome = await bluetooth.invoke(item.label, parameters: ActionParameters(action: item.id, inputs: submitted))
            guard bluetooth.generation == session else { return }
            switch outcome {
            case .completed:
                draft.removeAll()
            case .invalidInputs(let fields):
                let ids = Set(inputs.map(\.id))
                errors = fields.filter { ids.contains($0.key) }
                if errors.isEmpty {
                    bluetooth.enqueue("The device rejected the submitted input.", severity: .error, automatic: false)
                } else {
                    focusedInput = inputs.first { errors[$0.id] != nil }?.id
                }
            case .failed:
                break
            }
        }
    }
}

private struct DeviceSlider: View {
    let item: Item
    let range: ClosedRange<Double>
    let value: Double
    let commit: (Double) -> Void
    let draft: (Double) -> Void
    @State private var position: Double?
    @State private var editing = false

    var body: some View {
        let shown = position ?? clamped(value, to: range)
        let current = Binding(get: { shown }, set: { position = $0; draft($0) })
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent(item.label, value: display(item.numericValue(shown), unit: item.unit))
            Group {
                if let step = item.step {
                    Slider(value: current, in: range, step: step, onEditingChanged: editingChanged)
                } else {
                    Slider(value: current, in: range, onEditingChanged: editingChanged)
                }
            }
            .accessibilityLabel(item.label)
            .accessibilityValue(display(item.numericValue(shown), unit: item.unit))
            .accessibilityAdjustableAction { direction in
                let step = item.step ?? (range.upperBound - range.lowerBound) / 20
                switch direction {
                case .increment: commit(clamped(shown + step, to: range))
                case .decrement: commit(clamped(shown - step, to: range))
                @unknown default: break
                }
            }
        }
        .onChange(of: value) { _, _ in if !editing { position = nil } }
    }

    private func editingChanged(_ isEditing: Bool) {
        editing = isEditing
        if !isEditing, let position {
            commit(position)
            self.position = nil
        }
    }
}

@MainActor private func fieldError(_ item: Item, bluetooth: Bluetooth) -> String? {
    if let text = bluetooth.numericInput[item.id], parseNumber(text, integer: item.type == "integer") == nil {
        return item.type == "integer" ? "Enter a whole number." : "Enter a number."
    }
    return bluetooth.edits[item.id].flatMap { item.validationError($0) }
}

private func parseNumber(_ input: String, integer: Bool) -> Value? {
    let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
    if integer { return Int64(text).map(Value.integer) }
    let separator = Locale.current.decimalSeparator ?? "."
    guard let number = Double(text.replacingOccurrences(of: separator, with: ".")), number.isFinite else { return nil }
    return .decimal(number)
}

private func numericText(_ value: Value) -> String {
    switch value {
    case .integer(let v): v.formatted(.number.grouping(.never))
    case .decimal(let v): v.formatted(.number.grouping(.never).precision(.significantDigits(1...17)))
    default: ""
    }
}

private func display(_ value: Value, unit: String?) -> String {
    guard value != .null, let unit else { return value.label }
    return "\(value.label) \(unit)"
}

private func clamped(_ value: Double, to range: ClosedRange<Double>) -> Double {
    min(max(value, range.lowerBound), range.upperBound)
}

func deviceSymbol(_ name: String?, fallback: String) -> String {
    guard let name, !name.isEmpty else { return fallback }
    #if canImport(UIKit)
    return UIImage(systemName: name) == nil ? fallback : name
    #else
    return name
    #endif
}

func emphasisColor(_ emphasis: String?) -> Color {
    switch emphasis {
    case "success": .green
    case "warning": .orange
    case "error": .red
    default: .accentColor
    }
}
