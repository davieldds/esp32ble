import CoreBluetooth
import SwiftUI

@main
struct ESP32BLE: App {
    @State private var bluetooth = Bluetooth()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            DeviceList(bluetooth: bluetooth)
                .onChange(of: scenePhase, initial: true) { _, phase in
                    bluetooth.setVisible(phase != .background)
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
    @Environment(\.scenePhase) private var scenePhase
    @State private var edits: [String: Value] = [:]
    @State private var numericInput: [String: String] = [:]

    private var canEdit: Bool { bluetooth.ready && !bluetooth.busy }

    var body: some View {
        Form {
            if let problem = bluetooth.problem {
                ContentUnavailableView("Unable to Open Device", systemImage: "exclamationmark.circle",
                                       description: Text(problem))
            } else if let descriptor = bluetooth.descriptor {
                if let notice = bluetooth.notice {
                    Section { Text(notice).font(.subheadline) }
                }
                ForEach(descriptor.groups) { group in
                    let items = group.items.filter(\.isSupported)
                    if !items.isEmpty {
                        Section(group.label) {
                            ForEach(items) { item in row(item) }
                        }
                    }
                }
                if descriptor.items.contains(where: { $0.kind == "setting" }) {
                    Section {
                        Button("Save Settings") {
                            Task { if await bluetooth.save(edits) { clearDraft() } }
                        }
                        .disabled(!canEdit || edits.isEmpty || invalidDraft)
                    }
                }
            } else {
                Section {
                    HStack {
                        ProgressView()
                        Text(bluetooth.connectionStatus)
                    }
                    if let failure = bluetooth.connectionFailure {
                        Text(failure).font(.footnote).foregroundStyle(.secondary)
                    }
                    if let notice = bluetooth.notice { Text(notice).font(.subheadline) }
                }
            }
        }
        .navigationTitle(bluetooth.descriptor?.name ?? name)
        .refreshable { await bluetooth.refresh() }
        .onChange(of: bluetooth.generation) { _, _ in clearDraft() }
        .task(id: PollKey(generation: bluetooth.generation,
                          enabled: bluetooth.ready && scenePhase == .active)) {
            await runPolling()
        }
    }

    private struct PollKey: Equatable {
        let generation: Int
        let enabled: Bool
    }

    private func runPolling() async {
        guard scenePhase == .active, bluetooth.ready,
              let descriptor = bluetooth.descriptor,
              descriptor.items.contains(where: { $0.kind == "status" }) else { return }

        let interval = descriptor.items
            .filter { $0.kind == "status" }
            .compactMap(\.refreshIntervalMs)
            .filter { $0 > 0 }
            .min()

        await bluetooth.refresh()
        guard let interval else { return }
        while !Task.isCancelled {
            do { try await Task.sleep(for: .milliseconds(interval)) }
            catch { return }
            while bluetooth.busy {
                do { try await Task.sleep(for: .milliseconds(50)) }
                catch { return }
            }
            guard bluetooth.ready, !Task.isCancelled else { return }
            await bluetooth.refresh()
        }
    }

    @ViewBuilder private func row(_ item: Item) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            switch item.kind {
            case "status":
                LabeledContent(item.label) { Text(display(bluetooth.values[item.id] ?? .null, unit: item.unit)) }
            case "setting":
                setting(item).disabled(!canEdit)
            case "action":
                Button(item.label) { Task { await bluetooth.invoke(item) } }
                    .disabled(!canEdit)
            default:
                EmptyView()
            }
            if let help = item.help {
                Text(help).font(.footnote).foregroundStyle(.secondary)
            }
            if let error = localError(item) ?? bluetooth.fields[item.id] {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        }
    }

    private func display(_ value: Value, unit: String?) -> String {
        guard value != .null, let unit else { return value.label }
        return "\(value.label) \(unit)"
    }

    private func value(_ item: Item) -> Value {
        edits[item.id] ?? bluetooth.configuration?.values[item.id] ?? .null
    }

    private func store(_ value: Value, for item: Item) {
        if value == bluetooth.configuration?.values[item.id] { edits.removeValue(forKey: item.id) }
        else { edits[item.id] = value }
    }

    @ViewBuilder private func setting(_ item: Item) -> some View {
        switch item.type {
        case "toggle":
            Toggle(item.label, isOn: Binding(get: { value(item) == .toggle(true) },
                                             set: { store(.toggle($0), for: item) }))
        case "choice":
            let options = item.choices ?? []
            Picker(item.label, selection: Binding(get: { value(item) }, set: { store($0, for: item) })) {
                if !options.contains(value(item)) {
                    Text("Select…").tag(value(item))
                }
                ForEach(options, id: \.self) { option in
                    Text(display(option, unit: item.unit)).tag(option)
                }
            }
        case "integer", "decimal":
            LabeledContent(item.label) {
                HStack(spacing: 4) {
                    TextField(item.label, text: Binding(
                        get: { numericInput[item.id] ?? value(item).number.map {
                            if case .integer(let integer) = value(item) { return integer.formatted(.number.grouping(.never)) }
                            return $0.formatted(.number.grouping(.never).precision(.significantDigits(1...17)))
                        } ?? "" },
                        set: { text in
                            numericInput[item.id] = text
                            if let parsed = parse(text, for: item) { store(parsed, for: item) }
                            else { edits.removeValue(forKey: item.id) }
                        }
                    ))
                    .multilineTextAlignment(.trailing)
                    .autocorrectionDisabled()
                    if let unit = item.unit { Text(unit).foregroundStyle(.secondary) }
                }
            }
        case "text":
            LabeledContent(item.label) {
                TextField(item.label, text: Binding(
                    get: { if case .text(let text) = value(item) { return text }; return "" },
                    set: { store(.text($0), for: item) }
                ))
                .multilineTextAlignment(.trailing)
                .autocorrectionDisabled()
            }
        default:
            EmptyView()
        }
    }

    private func parse(_ input: String, for item: Item) -> Value? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if item.type == "integer" { return Int64(text).map(Value.integer) }
        let separator = Locale.current.decimalSeparator ?? "."
        guard let number = Double(text.replacingOccurrences(of: separator, with: ".")),
              number.isFinite else { return nil }
        return .decimal(number)
    }

    private func localError(_ item: Item) -> String? {
        if let text = numericInput[item.id], parse(text, for: item) == nil {
            return item.type == "integer" ? "Enter a whole number." : "Enter a number."
        }
        return edits[item.id].flatMap { item.validationError($0) }
    }

    private var invalidDraft: Bool {
        bluetooth.descriptor?.items.contains { localError($0) != nil } ?? false
    }

    private func clearDraft() {
        edits = [:]
        numericInput = [:]
    }
}
