import CoreBluetooth
import Foundation
import Observation

struct Device: Identifiable, Codable, Hashable {
    let id: UUID
    var name: String
}

@MainActor
@Observable
final class Bluetooth: NSObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    private let service = CBUUID(string: "cc5a0001-ee73-47b5-a375-27983ce8da84")
    private let requestID = CBUUID(string: "cc5a0002-ee73-47b5-a375-27983ce8da84")
    private let responseID = CBUUID(string: "cc5a0003-ee73-47b5-a375-27983ce8da84")
    private let storageKey = "savedDevices"
    private(set) var saved: [Device] = []
    private(set) var nearby: [UUID: Device] = [:]
    private(set) var state: CBManagerState = .unknown
    private(set) var selected: Device?
    private(set) var ready = false
    private(set) var problem: String?
    private(set) var connectionStatus = "Connecting…"
    private(set) var connectionFailure: String?
    private(set) var notice: String?
    private(set) var descriptor: Descriptor?
    private(set) var values: [String: Value] = [:]
    private(set) var configuration: Configuration?
    private(set) var fields: [String: String] = [:]
    private(set) var busy = false
    private(set) var generation = 0

    @ObservationIgnored private var central: CBCentralManager!
    @ObservationIgnored private var candidates: [UUID: CBPeripheral] = [:]
    @ObservationIgnored private var sightings: [UUID: Date] = [:]
    @ObservationIgnored private var active: CBPeripheral?
    @ObservationIgnored private var cancelling: CBPeripheral?
    @ObservationIgnored private var requestCharacteristic: CBCharacteristic?
    @ObservationIgnored private var responseCharacteristic: CBCharacteristic?
    @ObservationIgnored private var requestIDs = RequestIDs()
    @ObservationIgnored private var pending: Pending?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var connectionTimeout: Task<Void, Never>?
    @ObservationIgnored private var setup: Task<Void, Never>?
    @ObservationIgnored private var connectedBefore = false
    @ObservationIgnored private var visible = true

    private struct Pending {
        let continuation: CheckedContinuation<Data, Error>
        let data: Data
        var offset = 0
        var writing = false
        var frame = Frame()
        var response: Data?
        let timeout: Task<Void, Never>
    }

    override init() {
        super.init()
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let devices = try? JSONDecoder().decode([Device].self, from: data) {
            saved = devices
        }
        central = CBCentralManager(delegate: self, queue: nil)
    }

    var devices: [Device] {
        (saved.filter { nearby[$0.id] == nil } + Array(nearby.values)).sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
        }
    }

    func isSaved(_ device: Device) -> Bool { saved.contains { $0.id == device.id } }

    func remove(_ device: Device) {
        saved.removeAll { $0.id == device.id }
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: storageKey) }
    }

    func select(_ device: Device) {
        guard selected == nil else { return }
        selected = device
        connectedBefore = isSaved(device)
        connectionFailure = nil
        connectionStatus = "Connecting…"
        connect()
    }

    func close() {
        selected = nil
        connectedBefore = false
        notice = nil
        retry?.cancel()
        if let active { cancel(active) }
        resetSession()
        connectionFailure = nil
        problem = nil
    }

    func setVisible(_ visible: Bool) {
        self.visible = visible
        if visible {
            scan()
            if active == nil && problem == nil { connect() }
        } else {
            central.stopScan()
            monitor?.cancel()
        }
    }

    private func scan() {
        guard visible, state == .poweredOn else { return }
        if !central.isScanning {
            central.scanForPeripherals(withServices: [service], options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        }
        monitor?.cancel()
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                self?.refreshAvailability()
                do { try await Task.sleep(for: .seconds(2)) }
                catch { return }
            }
        }
    }

    private func refreshAvailability() {
        let now = Date()
        let connected = central.retrieveConnectedPeripherals(withServices: [service])
        for p in connected { record(p, name: p.name) }
        for (id, date) in sightings where now.timeIntervalSince(date) > 8 {
            nearby.removeValue(forKey: id)
            sightings.removeValue(forKey: id)
            if active?.identifier != id { candidates.removeValue(forKey: id) }
        }
    }

    private func record(_ p: CBPeripheral, name: String?) {
        let name = name ?? nearby[p.identifier]?.name ?? saved.first { $0.id == p.identifier }?.name ?? "ESP32 device"
        candidates[p.identifier] = p
        sightings[p.identifier] = Date()
        let entry = Device(id: p.identifier, name: name)
        if nearby[p.identifier] != entry { nearby[p.identifier] = entry }
    }

    private func connect() {
        guard visible, let selected, active == nil, problem == nil else { return }
        guard state == .poweredOn else {
            connectionStatus = "Waiting for Bluetooth…"
            return
        }
        guard cancelling == nil else {
            connectionStatus = "Finishing the previous connection…"
            return
        }
        guard let p = candidates[selected.id] ?? central.retrievePeripherals(withIdentifiers: [selected.id]).first else {
            connectionStatus = "Looking for the device…"
            scheduleReconnect()
            return
        }
        retry?.cancel()
        connectionStatus = connectionFailure == nil ? "Connecting…" : "Reconnecting…"
        active = p
        p.delegate = self
        central.connect(p, options: nil)
        connectionTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) }
            catch { return }
            guard let self, self.active === p, !self.ready, self.problem == nil else { return }
            self.disconnect(p, with: LinkError.timeout)
        }
    }

    private func scheduleReconnect() {
        guard selected != nil, visible, state == .poweredOn, problem == nil else { return }
        retry?.cancel()
        retry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) }
            catch { return }
            self?.connect()
        }
    }

    private func resetSession() {
        ready = false
        generation += 1
        connectionTimeout?.cancel()
        setup?.cancel()
        setup = nil
        complete(.failure(LinkError.unavailable))
        requestCharacteristic = nil
        responseCharacteristic = nil
        descriptor = nil
        configuration = nil
        fields = [:]
        values = [:]
        busy = false
    }

    private func cancel(_ peripheral: CBPeripheral) {
        // Core Bluetooth finishes cancellation asynchronously. Keep its callback
        // separate from the next connection, which may reuse this same object.
        cancelling = peripheral
        active = nil
        central.cancelPeripheralConnection(peripheral)
    }

    private func disconnect(_ peripheral: CBPeripheral, with error: Error) {
        guard active === peripheral else { return }
        cancel(peripheral)
        handleConnectionLoss(error)
    }

    private func handleConnectionLoss(_ error: Error) {
        let stage = connectionStatus.trimmingCharacters(in: CharacterSet(charactersIn: "…"))
        connectionFailure = "\(stage): \(error.localizedDescription)"
        resetSession()
        if connectedBefore {
            connectionStatus = "Reconnecting…"
            scheduleReconnect()
        } else {
            problem = "\(connectionFailure ?? error.localizedDescription) Check pairing in Settings → Bluetooth."
        }
    }

    private func connectionEnded(_ peripheral: CBPeripheral, error: Error?) {
        if cancelling === peripheral {
            cancelling = nil
            if !connectedBefore && problem == nil { connect() }
            else { scheduleReconnect() }
            return
        }
        guard active === peripheral else { return }
        active = nil
        handleConnectionLoss(error ?? LinkError.unavailable)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        state = central.state
        if state == .poweredOn {
            scan()
            if problem == nil { connect() }
        } else {
            monitor?.cancel()
            nearby = [:]
            sightings = [:]
            candidates = [:]
            active = nil
            cancelling = nil
            resetSession()
            connectionStatus = "Waiting for Bluetooth…"
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        record(peripheral, name: advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard active === peripheral else { return }
        connectionStatus = "Finding the device service…"
        peripheral.discoverServices([service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        connectionEnded(peripheral, error: error)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        connectionEnded(peripheral, error: error)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard active === peripheral else { return }
        guard error == nil, let match = peripheral.services?.first(where: { $0.uuid == service }) else {
            disconnect(peripheral, with: error ?? LinkError.malformed)
            return
        }
        peripheral.discoverCharacteristics([requestID, responseID], for: match)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard active === peripheral else { return }
        guard error == nil,
              let request = service.characteristics?.first(where: { $0.uuid == requestID && $0.properties.contains(.write) }),
              let response = service.characteristics?.first(where: { $0.uuid == responseID && $0.properties.contains(.indicate) }) else {
            disconnect(peripheral, with: error ?? LinkError.malformed)
            return
        }
        requestCharacteristic = request
        responseCharacteristic = response
        connectionStatus = "Subscribing to device responses…"
        peripheral.setNotifyValue(true, for: response)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard active === peripheral, characteristic === responseCharacteristic else { return }
        guard error == nil, characteristic.isNotifying else {
            disconnect(peripheral, with: error ?? LinkError.unavailable)
            return
        }
        setup = Task { [weak self] in await self?.loadSession() }
    }

    private func loadSession() async {
        let session = generation
        connectionStatus = "Loading the device interface…"
        do {
            let description: Descriptor = try await request("device.describe", Empty?.none)
            guard generation == session else { return }
            guard description.isSupported else {
                throw LinkError.incompatible(description.protocolMajor, description.protocolMinor,
                                             description.schemaMajor, description.schemaMinor)
            }
            if description.items.contains(where: { $0.kind == "setting" }) {
                connectionStatus = "Reading device settings…"
                let result: Configuration = try await request("config.get", Empty?.none)
                guard generation == session else { return }
                configuration = result
            }
            descriptor = description
            if var device = selected {
                device.name = description.name
                saved.removeAll { $0.id == device.id }
                saved.append(device)
                persist()
            }
            connectedBefore = true
            connectionStatus = "Connected"
            connectionFailure = nil
            ready = true
            connectionTimeout?.cancel()
        } catch {
            guard generation == session, let active else { return }
            if case LinkError.incompatible = error {
                problem = error.localizedDescription
                connectionTimeout?.cancel()
            } else {
                disconnect(active, with: error)
            }
        }
    }

    private func request<P: Encodable, R: Decodable>(_ method: String, _ params: P?) async throws -> R {
        let session = generation
        while pending != nil {
            try await Task.sleep(for: .milliseconds(25))
            guard generation == session else { throw LinkError.unavailable }
        }
        try Task.checkCancellation()
        guard active != nil, requestCharacteristic != nil else { throw LinkError.unavailable }
        let id = try requestIDs.next()
        let data = try Frame.encode(JSONEncoder().encode(Request(id: id, method: method, params: params)))
        let body = try await withCheckedThrowingContinuation { continuation in
            let timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(12)) }
                catch { return }
                guard let self, let active = self.active else { return }
                self.complete(.failure(LinkError.timeout))
                self.disconnect(active, with: LinkError.timeout)
            }
            pending = Pending(continuation: continuation, data: data, timeout: timeout)
            writeNext()
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let reply = try decoder.decode(Response<R>.self, from: body)
        guard reply.v == 1, reply.id == id else { throw LinkError.malformed }
        if let error = reply.error { throw error }
        guard let result = reply.result else { throw LinkError.malformed }
        return result
    }

    private func writeNext() {
        guard let p = active, let c = requestCharacteristic, let operation = pending else { return }
        if operation.offset == operation.data.count {
            if let response = operation.response { complete(.success(response)) }
            return
        }
        let limit = min(244, p.maximumWriteValueLength(for: .withResponse))
        guard limit > 0 else { disconnect(p, with: LinkError.malformed); return }
        let end = min(operation.offset + limit, operation.data.count)
        pending?.offset = end
        pending?.writing = true
        p.writeValue(operation.data.subdata(in: operation.offset..<end), for: c, type: .withResponse)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard active === peripheral, characteristic === requestCharacteristic, pending != nil else { return }
        if let error { disconnect(peripheral, with: error); return }
        pending?.writing = false
        writeNext()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard active === peripheral, characteristic === responseCharacteristic, pending != nil else { return }
        do {
            if let error { throw error }
            guard let bytes = characteristic.value else { throw LinkError.malformed }
            if let response = try pending?.frame.append(bytes) {
                pending?.response = response
                if pending?.writing == false { writeNext() }
            }
        } catch {
            disconnect(peripheral, with: error)
        }
    }

    private func complete(_ result: Result<Data, Error>) {
        guard let operation = pending else { return }
        pending = nil
        operation.timeout.cancel()
        operation.continuation.resume(with: result)
    }

    func refresh() async {
        guard ready, !busy else { return }
        let session = generation
        do {
            let result: Snapshot = try await request("status.get", Empty?.none)
            if generation == session { values = result.values }
        } catch {
            if generation == session, !Task.isCancelled { notice = error.localizedDescription }
        }
    }

    func save(_ edits: [String: Value]) async -> Bool {
        guard ready, !busy, !edits.isEmpty, let configuration else { return false }
        busy = true
        fields = [:]
        notice = nil
        let session = generation
        defer { if generation == session { busy = false } }
        do {
            let result: Configuration = try await request("config.patch", SaveParameters(revision: configuration.revision, values: edits))
            guard generation == session else { return false }
            self.configuration = result
            notice = "Settings saved."
            return true
        } catch {
            guard generation == session else { return false }
            if let failure = error as? DeviceFailure {
                fields = failure.fields ?? [:]
                if failure.code == "revision_conflict" {
                    do {
                        let latest: Configuration = try await request("config.get", Empty?.none)
                        guard generation == session else { return false }
                        self.configuration = latest
                        notice = "Settings changed on the device. Review your edits before saving again."
                    } catch { if generation == session { notice = error.localizedDescription } }
                    return false
                }
            }
            notice = error.localizedDescription
            return false
        }
    }

    func invoke(_ item: Item) async {
        guard ready, !busy else { return }
        busy = true
        notice = nil
        let session = generation
        defer { if generation == session { busy = false } }
        do {
            let _: Empty = try await request("action.invoke", ActionParameters(action: item.id))
            if generation == session { notice = "\(item.label) completed." }
        } catch {
            guard selected != nil else { return }
            if generation != session {
                notice = "Connection interrupted. The outcome of “\(item.label)” is unknown."
            } else {
                notice = error.localizedDescription
            }
        }
    }
}
