import CoreBluetooth
import CoreLocation
import Foundation
import Observation
import OSLog

struct Device: Identifiable, Codable, Hashable {
    let id: UUID
    var name: String
}

private final class AGPSRedirects: NSObject, URLSessionTaskDelegate {
    static func allows(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.isEmpty == false &&
            url.user == nil && url.password == nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard let url = request.url, Self.allows(url) else { return nil }
        return request
    }
}

@MainActor
@Observable
final class Bluetooth: NSObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate,
                       @preconcurrency CLLocationManagerDelegate {
    private let service = CBUUID(string: "cc5a0001-ee73-47b5-a375-27983ce8da84")
    private let requestID = CBUUID(string: "cc5a0002-ee73-47b5-a375-27983ce8da84")
    private let responseID = CBUUID(string: "cc5a0003-ee73-47b5-a375-27983ce8da84")
    private let eventID = CBUUID(string: "cc5a0004-ee73-47b5-a375-27983ce8da84")
    private let storageKey = "savedDevices"
    private let descriptorCache = DescriptorCache()
    private let logger = Logger(subsystem: "cz.ok2dds.esp32ble", category: "BLESetup")
    private(set) var saved: [Device] = []
    private(set) var nearby: [UUID: Device] = [:]
    private(set) var state: CBManagerState = .unknown
    private(set) var selected: Device?
    private(set) var ready = false
    private(set) var problem: String?
    private(set) var connectionStatus = "Connecting…"
    private(set) var connectionFailure: String?
    private(set) var messages: [OverlayMessage] = []
    private(set) var elementStates: [String: ElementState] = [:]
    private(set) var stateSynchronized = false
    private(set) var edits: [String: Value] = [:]
    private(set) var numericInput: [String: String] = [:]
    private(set) var stale: Set<String> = []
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
    @ObservationIgnored private var eventCharacteristic: CBCharacteristic?
    @ObservationIgnored private var eventFrame = Frame()
    @ObservationIgnored private var eventTimeout: Task<Void, Never>?
    @ObservationIgnored private var eventSubscription: CheckedContinuation<Void, Error>?
    @ObservationIgnored private var lastEvent: UInt32?
    @ObservationIgnored private var bufferedEvents: [DeviceEvent] = []
    @ObservationIgnored private var stateSync: Task<Void, Never>?
    @ObservationIgnored private var agpsTransfer: Task<Void, Never>?
    @ObservationIgnored private var locationManager: CLLocationManager?
    @ObservationIgnored private var locationSequence: UInt32?
    @ObservationIgnored private var locationTimeout: Task<Void, Never>?
    @ObservationIgnored private var nextLocationRequest: ContinuousClock.Instant?
    @ObservationIgnored private var foreground = true
    @ObservationIgnored private var requestIDs = RequestIDs()
    @ObservationIgnored private var pending: Pending?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var connectionTimeout: Task<Void, Never>?
    @ObservationIgnored private var setupDeadline: Task<Void, Never>?
    @ObservationIgnored private var setup: Task<Void, Never>?
    @ObservationIgnored private var connectedBefore = false
    @ObservationIgnored private var visible = true

    private struct Pending {
        let id: UInt32
        let method: String
        let deadline: ContinuousClock.Instant
        let continuation: CheckedContinuation<Data, Error>
        let data: Data
        var offset = 0
        var writing = false
        var frame = Frame()
        var response: Data?
        var timeout: Task<Void, Never>?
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
        descriptorCache.remove(for: device.id)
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
        retry?.cancel()
        if let active { cancel(active) }
        resetSession()
        connectionFailure = nil
        problem = nil
    }

    func setVisible(_ visible: Bool, foreground: Bool) {
        self.visible = visible
        self.foreground = foreground
        if !foreground { messages = [] }
        if !visible { clearAGPSLocation() }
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
        active = p
        p.delegate = self
        setupStage(connectionFailure == nil ? "Connecting…" : "Reconnecting…", awaitingCallback: true)
        setupDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(120)) }
            catch { return }
            guard let self, self.active === p, !self.ready else { return }
            self.disconnect(p, with: LinkError.setupDeadline)
        }
        central.connect(p, options: nil)
    }

    private func setupStage(_ title: String, awaitingCallback: Bool = false) {
        connectionStatus = title
        logger.info("BLE setup: \(title, privacy: .public)")
        connectionTimeout?.cancel()
        connectionTimeout = nil
        guard awaitingCallback, let peripheral = active else { return }
        connectionTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) }
            catch { return }
            guard let self, self.active === peripheral, !self.ready else { return }
            self.disconnect(peripheral, with: LinkError.timeout)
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
        connectionTimeout = nil
        setupDeadline?.cancel()
        setupDeadline = nil
        setup?.cancel()
        setup = nil
        complete(.failure(LinkError.unavailable))
        requestCharacteristic = nil
        responseCharacteristic = nil
        eventCharacteristic = nil
        eventSubscription?.resume(throwing: LinkError.unavailable)
        eventSubscription = nil
        eventTimeout?.cancel()
        eventTimeout = nil
        eventFrame = Frame()
        stateSync?.cancel()
        stateSync = nil
        agpsTransfer?.cancel()
        agpsTransfer = nil
        clearAGPSLocation()
        lastEvent = nil
        bufferedEvents = []
        elementStates = [:]
        stateSynchronized = false
        edits = [:]
        numericInput = [:]
        stale = []
        messages = []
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
        logger.error("BLE stopped at \(stage, privacy: .public): \(error.localizedDescription, privacy: .private)")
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
        setupStage("Finding the device service…", awaitingCallback: true)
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
        setupStage("Finding device characteristics…", awaitingCallback: true)
        peripheral.discoverCharacteristics([requestID, responseID, eventID], for: match)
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
        eventCharacteristic = service.characteristics?.first { $0.uuid == eventID && $0.properties.contains(.indicate) }
        setupStage("Subscribing to device responses…", awaitingCallback: true)
        peripheral.setNotifyValue(true, for: response)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard active === peripheral else { return }
        if characteristic === eventCharacteristic, let subscription = eventSubscription {
            eventSubscription = nil
            if let error { subscription.resume(throwing: error) }
            else if characteristic.isNotifying { subscription.resume() }
            else { subscription.resume(throwing: LinkError.unavailable) }
            return
        }
        guard characteristic === responseCharacteristic else { return }
        guard error == nil, characteristic.isNotifying else {
            disconnect(peripheral, with: error ?? LinkError.unavailable)
            return
        }
        guard setup == nil else { return }
        setupStage("Checking the device interface…")
        setup = Task { [weak self] in await self?.loadSession() }
    }

    private func loadSession() async {
        let session = generation
        do {
            let description = try await loadDescriptor(session: session)
            try checkSession(session)
            if description.items.contains(where: { $0.kind == "setting" }) {
                setupStage("Reading device settings…")
                let result: Configuration = try await request("config.get", Empty?.none)
                try checkSession(session)
                configuration = result
            }
            descriptor = description
            setupStage("Reading device control state…")
            try await synchronizeState(session: session)
            try checkSession(session)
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
            setupDeadline?.cancel()
            logger.info("BLE setup complete")
            if !stateSynchronized { scheduleStateSync() }
        } catch {
            guard generation == session, let active else { return }
            logger.error("BLE setup failed at \(self.connectionStatus, privacy: .public): \(error.localizedDescription, privacy: .private)")
            switch error {
            case LinkError.incompatible, LinkError.unsupportedContent:
                problem = error.localizedDescription
                cancel(active)
                resetSession()
            case is DecodingError:
                problem = "The device sent data that does not match its declared UI schema."
                cancel(active)
                resetSession()
            default:
                disconnect(active, with: error)
            }
        }
    }

    private func loadDescriptor(session: Int) async throws -> Descriptor {
        guard let device = selected?.id else { throw LinkError.unavailable }
        let cached: DescriptorCache.Entry?
        do {
            cached = try descriptorCache.load(for: device)
        } catch {
            logger.info("Discarding an unreadable UI descriptor cache")
            descriptorCache.remove(for: device)
            cached = nil
        }

        var result = try await describe(ifRevision: cached?.revision, session: session)
        if case .unchanged = result, result.confirmedDescriptor(cached) == nil, cached != nil {
            logger.info("Unmatched unchanged reply; requesting the full UI descriptor")
            result = try await describe(ifRevision: nil, session: session)
        }
        let confirmed = result.confirmedDescriptor(cached)
        if confirmed == nil { _ = try fullHeader(from: result) }

        // Check the descriptor version first so legacy firmware gets a compatibility error.
        guard let eventCharacteristic, let active else {
            throw LinkError.unsupportedContent("This device is missing the required event characteristic.")
        }
        setupStage("Subscribing to device events…", awaitingCallback: true)
        try await withCheckedThrowingContinuation { continuation in
            eventSubscription = continuation
            active.setNotifyValue(true, for: eventCharacteristic)
        }
        try checkSession(session)
        setupStage("Loading the device interface…")

        if let confirmed {
            logger.info("UI descriptor cache hit; no descriptor pages transferred")
            return confirmed
        }

        var header = try fullHeader(from: result)
        let description: Descriptor
        do {
            description = try await readDescriptor(header, session: session)
        } catch let failure as RPCFailure where failure.error.code == "revision_expired" {
            // A UI change can invalidate a paged snapshot while it is being read.
            header = try fullHeader(from: await describe(ifRevision: nil, session: session))
            description = try await readDescriptor(header, session: session)
        }
        do {
            if try !descriptorCache.store(description, header: header, for: device) {
                descriptorCache.remove(for: device)
            }
        } catch {
            logger.info("Could not save the UI descriptor to the local cache")
        }
        return description
    }

    private func describe(ifRevision: String?, session: Int) async throws -> DescribeResult {
        let result: DescribeResult
        do {
            result = try await request("device.describe", ifRevision.map { DescribeParameters(ifRevision: $0) })
        } catch let failure as RPCFailure where ifRevision != nil &&
            ["invalid_request", "invalid_params", "unknown_parameter"].contains(failure.error.code) {
            // A device can downgrade to firmware that rejects the optional parameter.
            result = try await request("device.describe", DescribeParameters?.none)
        }
        try checkSession(session)
        return result
    }

    private func fullHeader(from result: DescribeResult) throws -> DescriptorHeader {
        guard case .full(let header) = result else {
            throw LinkError.unsupportedContent("The device did not provide a full UI descriptor when requested.")
        }
        guard header.isSupported else {
            throw LinkError.incompatible(header.protocolMajor, header.protocolMinor, header.schemaMajor, header.schemaMinor)
        }
        return header
    }

    private func readDescriptor(_ header: DescriptorHeader, session: Int) async throws -> Descriptor {
        var tabs = header.tabs ?? []
        var page = PageCursor(header.nextCursor)
        var pageCount = 1
        while let cursor = try page.next() {
            guard let revision = header.revision, !revision.isEmpty else {
                throw LinkError.unsupportedContent("The paged UI descriptor has no revision.")
            }
            setupStage("Loading device interface page \(pageCount + 1)…")
            let result: DescriptorPage = try await request("ui.describe_page", DescriptorPageParameters(revision: revision, cursor: cursor))
            try checkSession(session)
            guard result.revision == revision else {
                throw LinkError.unsupportedContent("The UI descriptor changed during transfer.")
            }
            tabs += result.tabs
            page.cursor = result.nextCursor
            pageCount += 1
        }
        let description = try Descriptor(header: header, fragments: tabs)
        logger.info("Received UI descriptor in \(pageCount, privacy: .public) page(s)")
        return description
    }

    func request<P: Encodable, R: Decodable>(_ method: String, _ params: P?,
                                             success: String? = nil, check: (() -> Bool)? = nil) async throws -> R {
        let session = generation
        while pending != nil {
            try await Task.sleep(for: .milliseconds(25))
            guard generation == session else { throw LinkError.unavailable }
        }
        try checkSession(session)
        guard check?() != false else { throw CancellationError() }
        guard active != nil, requestCharacteristic != nil else { throw LinkError.unavailable }
        let id = try requestIDs.next()
        let data = try Frame.encode(JSONEncoder().encode(Request(id: id, method: method, params: params)))
        let body = try await withCheckedThrowingContinuation { continuation in
            pending = Pending(id: id, method: method, deadline: ContinuousClock.now.advanced(by: .seconds(45)),
                              continuation: continuation, data: data)
            watchRequestProgress()
            writeNext()
        }
        try checkSession(session, cancel: false)
        let reply = try decoder().decode(Response<R>.self, from: body)
        guard reply.v == 1, reply.id == id else { throw LinkError.malformed }
        if let error = reply.error { throw RPCFailure(error: error, message: reply.message) }
        guard let result = reply.result else { throw LinkError.malformed }
        if let message = reply.message { enqueue(message, fallback: .info) }
        else if let success { enqueue(success, severity: .success, automatic: true) }
        return result
    }

    private func watchRequestProgress() {
        guard let id = pending?.id, let method = pending?.method, let deadline = pending?.deadline else { return }
        pending?.timeout?.cancel()
        let expires = min(deadline, ContinuousClock.now.advanced(by: .seconds(12)))
        pending?.timeout = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: expires) }
            catch { return }
            guard !Task.isCancelled, let self, self.pending?.id == id,
                  let active = self.active else { return }
            let error = LinkError.requestTimeout(method)
            self.complete(.failure(error))
            self.disconnect(active, with: error)
        }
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
        watchRequestProgress()
        writeNext()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard active === peripheral else { return }
        if characteristic === eventCharacteristic {
            receiveEventFragment(characteristic.value, error: error)
            return
        }
        guard characteristic === responseCharacteristic, pending != nil else { return }
        do {
            if let error { throw error }
            guard let bytes = characteristic.value, !bytes.isEmpty else { throw LinkError.malformed }
            watchRequestProgress()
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
        operation.timeout?.cancel()
        operation.continuation.resume(with: result)
    }

    private func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }

    func checkSession(_ session: Int, cancel: Bool = true) throws {
        if cancel { try Task.checkCancellation() }
        guard generation == session else { throw LinkError.unavailable }
    }

    private func receiveEventFragment(_ data: Data?, error: Error?) {
        do {
            if let error { throw error }
            guard let data else { throw LinkError.malformed }
            if let body = try eventFrame.append(data) {
                eventFrame = Frame()
                eventTimeout?.cancel()
                eventTimeout = nil
                let event = try decoder().decode(DeviceEvent.self, from: body)
                guard event.valid else { throw LinkError.malformed }
                receive(event)
            } else if eventTimeout == nil {
                eventTimeout = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(12))
                    guard !Task.isCancelled, let self, let active = self.active else { return }
                    self.disconnect(active, with: LinkError.timeout)
                }
            }
        } catch {
            if let active { disconnect(active, with: error) }
        }
    }

    private func receive(_ event: DeviceEvent) {
        if let lastEvent, event.sequence <= lastEvent { return }
        if bufferedEvents.contains(where: { $0.sequence == event.sequence }) { return }
        if let message = event.message { enqueue(message, fallback: .info) }
        if event.type == "agps_request", ready, descriptor?.schemaMinor == 4, let url = event.url {
            startAGPSDownload(url, sequence: event.sequence)
        }
        if event.type == "agps_location_request", ready, descriptor?.schemaMinor == 4 {
            startAGPSLocation(sequence: event.sequence)
        }
        if stateSynchronized, let lastEvent, event.sequence > lastEvent,
           event.sequence - lastEvent == 1 {
            apply(event)
            return
        }
        guard bufferedEvents.count < 64 else {
            if let active { disconnect(active, with: LinkError.malformed) }
            return
        }
        // Handle transient events on receipt; only state and sequence await the snapshot.
        bufferedEvents.append(event)
        stateSynchronized = false
        if ready { scheduleStateSync() }
    }

    private func startAGPSLocation(sequence: UInt32) {
        guard foreground else {
            sendAGPSLocation(method: "agps.location_error",
                             params: AGPSFailure(sequence: sequence, code: "inactive"))
            return
        }
        let now = ContinuousClock.now
        guard locationSequence == nil, nextLocationRequest.map({ $0 <= now }) != false else {
            sendAGPSLocation(method: "agps.location_error",
                             params: AGPSFailure(sequence: sequence, code: "rate_limited"))
            return
        }
        nextLocationRequest = now.advanced(by: .seconds(60))
        let manager = CLLocationManager()
        locationManager = manager
        locationSequence = sequence
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.delegate = self
        locationTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(25)) } catch { return }
            self?.failAGPSLocation("timeout")
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard manager === locationManager else { return }
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            manager.requestLocation()
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        default:
            failAGPSLocation("permission_denied")
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard manager === locationManager, let sequence = locationSequence else { return }
        let now = Date()
        guard let fix = locations.reversed().first(where: {
            CLLocationCoordinate2DIsValid($0.coordinate) && $0.horizontalAccuracy.isFinite &&
                $0.horizontalAccuracy >= 0 && abs($0.timestamp.timeIntervalSince(now)) <= 15
        }) else {
            failAGPSLocation("unavailable")
            return
        }
        clearAGPSLocation()
        sendAGPSLocation(method: "agps.location", params: AGPSLocation(
            sequence: sequence, latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude,
            horizontalAccuracyM: fix.horizontalAccuracy,
            timestampMs: Int64((fix.timestamp.timeIntervalSince1970 * 1000).rounded())
        ))
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard manager === locationManager else { return }
        failAGPSLocation((error as? CLError)?.code == .denied ? "permission_denied" : "unavailable")
    }

    private func failAGPSLocation(_ code: String) {
        guard let sequence = locationSequence else { return }
        clearAGPSLocation()
        sendAGPSLocation(method: "agps.location_error", params: AGPSFailure(sequence: sequence, code: code))
    }

    private func clearAGPSLocation() {
        locationTimeout?.cancel()
        locationTimeout = nil
        locationManager?.delegate = nil
        locationManager?.stopUpdatingLocation()
        locationManager = nil
        locationSequence = nil
    }

    private func sendAGPSLocation<P: Encodable>(method: String, params: P) {
        let session = generation
        Task { [weak self] in
            guard let self, self.generation == session, self.visible else { return }
            do {
                let _: Empty = try await self.request(method, params, check: { self.visible })
            } catch {
                self.logger.debug("Could not deliver A-GPS location response")
            }
        }
    }

    private func startAGPSDownload(_ url: String, sequence: UInt32) {
        guard agpsTransfer == nil else { return }
        let session = generation
        agpsTransfer = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == session { self.agpsTransfer = nil } }
            let bytes: Data
            do {
                bytes = try await Self.downloadAGPS(url)
            } catch {
                guard !Task.isCancelled, self.generation == session else { return }
                let failure = AGPSFailure(sequence: sequence, code: (error as? AGPSDownloadError)?.rawValue ?? "network")
                do {
                    let _: Empty = try await self.request("agps.error", failure)
                } catch {
                    self.logger.debug("Could not deliver A-GPS download error")
                }
                return
            }
            do {
                for offset in stride(from: 0, to: bytes.count, by: 1024) {
                    try self.checkSession(session)
                    let chunk = AGPSChunk(sequence: sequence, offset: offset, total: bytes.count,
                                          data: bytes.subdata(in: offset..<min(offset + 1024, bytes.count)))
                    let _: Empty = try await self.request("agps.chunk", chunk)
                }
            } catch {
                self.logger.debug("A-GPS transfer interrupted")
            }
        }
    }

    private enum AGPSDownloadError: String, Error {
        case invalidURL = "invalid_url"
        case http, size
    }

    private static func downloadAGPS(_ source: String) async throws -> Data {
        guard let url = URL(string: source), AGPSRedirects.allows(url) else {
            throw AGPSDownloadError.invalidURL
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        let session = URLSession(configuration: configuration, delegate: AGPSRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(from: url)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200 else {
            throw AGPSDownloadError.http
        }
        let maximum = 64 * 1024
        guard response.expectedContentLength <= maximum else { throw AGPSDownloadError.size }
        var data = Data()
        for try await byte in stream {
            guard data.count < maximum else { throw AGPSDownloadError.size }
            data.append(byte)
        }
        guard !data.isEmpty else { throw AGPSDownloadError.size }
        return data
    }

    private func synchronizeState(session: Int) async throws {
        let snapshot: UISnapshot = try await request("ui.state", Empty?.none)
        try checkSession(session)
        var states = snapshot.states
        var pages = PageCursor(snapshot.nextCursor)
        while let cursor = try pages.next() {
            let page: UISnapshot = try await request("ui.state_page", UIStateParameters(eventSequence: snapshot.eventSequence, cursor: cursor))
            try checkSession(session)
            guard page.eventSequence == snapshot.eventSequence, Set(states.keys).isDisjoint(with: page.states.keys) else {
                throw LinkError.malformed
            }
            states.merge(page.states) { current, _ in current }
            pages.cursor = page.nextCursor
        }
        lastEvent = snapshot.eventSequence
        elementStates = states
        discardUnavailableEdits()
        let events = bufferedEvents
        bufferedEvents = []
        for event in events {
            if event.sequence <= (lastEvent ?? 0) { continue }
            guard event.sequence - (lastEvent ?? 0) == 1, bufferedEvents.isEmpty else {
                bufferedEvents.append(event)
                continue
            }
            apply(event)
        }
        stateSynchronized = bufferedEvents.isEmpty
    }

    private func scheduleStateSync() {
        guard stateSync == nil else { return }
        let session = generation
        stateSync = Task { [weak self] in
            guard let self else { return }
            do {
                for _ in 0..<3 {
                    try await self.synchronizeState(session: session)
                    if self.stateSynchronized { break }
                }
                guard self.stateSynchronized else { throw LinkError.malformed }
                self.stateSync = nil
            } catch {
                guard self.generation == session, let active = self.active else { return }
                self.stateSync = nil
                self.disconnect(active, with: error)
            }
        }
    }

    private func apply(_ event: DeviceEvent) {
        lastEvent = event.sequence
        if let states = event.states {
            elementStates.merge(states) { _, next in next }
            discardUnavailableEdits()
        }
    }

    private func discardUnavailableEdits() {
        let allowed = descriptor?.availability(of: elementStates) ?? []
        edits = edits.filter { allowed.contains($0.key) }
        numericInput = numericInput.filter { allowed.contains($0.key) }
    }

    func isAvailable(_ id: String) -> Bool {
        ready && stateSynchronized && descriptor?.availability(of: elementStates).contains(id) == true
    }

    func updateDraft(_ value: Value?, for item: Item) {
        guard !busy, isAvailable(item.id) else { return }
        if value == configuration?.values[item.id] { edits[item.id] = nil }
        else { edits[item.id] = value }
    }

    func updateNumericInput(_ text: String, value: Value?, for item: Item) {
        guard !busy, isAvailable(item.id) else { return }
        numericInput[item.id] = text
        updateDraft(value, for: item)
    }

    func dismissMessage(_ id: UUID) {
        guard messages.first?.id == id else { return }
        messages.removeFirst()
    }

    private func enqueue(_ message: DeviceMessage, fallback: OverlayMessage.Severity) {
        enqueue(message.text, severity: message.severity.flatMap(OverlayMessage.Severity.init(rawValue:)) ?? fallback,
                automatic: message.dismiss.map { $0 == "automatic" } ?? (fallback == .success || fallback == .info))
    }

    func enqueue(_ text: String, severity: OverlayMessage.Severity, automatic: Bool) {
        guard foreground, selected != nil, !text.isEmpty else { return }
        if let last = messages.last,
           last.text == text, last.severity == severity, last.automatic == automatic { return }
        guard messages.count < 64 else { return }
        messages.append(OverlayMessage(text: text, severity: severity, automatic: automatic))
    }

    private func report(_ error: Error) {
        if let message = (error as? RPCFailure)?.message { enqueue(message, fallback: .error) }
        else { enqueue(error.localizedDescription, severity: .error, automatic: false) }
    }

    func refresh() async {
        guard ready, !busy else { return }
        let session = generation
        do {
            let result: Snapshot = try await request("status.get", Empty?.none)
            if generation == session {
                values = result.values
                stale = Set(result.stale ?? [])
            }
        } catch {
            if generation == session, !Task.isCancelled {
                stale = Set(values.keys)
            }
        }
    }

    func save() async {
        guard ready, stateSynchronized, !busy, !edits.isEmpty, let configuration else { return }
        busy = true
        fields = [:]
        let session = generation
        let draft = edits
        defer { if generation == session { busy = false } }
        do {
            let result: Configuration = try await request(
                "config.patch", SaveParameters(revision: configuration.revision, values: draft),
                success: "Settings saved.", check: { self.stateSynchronized && self.edits == draft })
            try checkSession(session, cancel: false)
            self.configuration = result
            edits = [:]
            numericInput = [:]
        } catch is CancellationError {
            if generation == session { enqueue("Settings changed before Save. Review the remaining edits.", severity: .warning, automatic: false) }
        } catch {
            guard generation == session else { return }
            if let failure = (error as? RPCFailure)?.error {
                fields = failure.fields ?? [:]
                if failure.code == "revision_conflict" {
                    do {
                        let latest: Configuration = try await request("config.get", Empty?.none)
                        try checkSession(session)
                        self.configuration = latest
                        enqueue("Settings changed on the device. Review your edits before saving again.", severity: .warning, automatic: false)
                    } catch { if generation == session { report(error) } }
                    return
                }
            }
            report(error)
        }
    }

    @discardableResult
    func invoke(_ label: String, parameters: ActionParameters) async -> ActionOutcome {
        guard ready, stateSynchronized, !busy else { return .failed }
        if parameters.object == nil, !isAvailable(parameters.action) { return .failed }
        busy = true
        let session = generation
        let device = selected?.id
        defer { if generation == session { busy = false } }
        do {
            let _: Empty = try await request("action.invoke", parameters, success: "\(label) completed.", check: {
                self.stateSynchronized && (parameters.object != nil || self.isAvailable(parameters.action))
            })
            return generation == session ? .completed : .failed
        } catch is CancellationError {
            return .failed
        } catch {
            guard selected?.id == device, device != nil else { return .failed }
            if generation != session {
                enqueue("Connection interrupted. The outcome of “\(label)” is unknown.", severity: .warning, automatic: false)
            } else if parameters.inputs != nil, let failure = error as? RPCFailure,
                      let fields = failure.error.fields, !fields.isEmpty {
                if let message = failure.message { enqueue(message, fallback: .error) }
                return .invalidInputs(fields)
            } else {
                report(error)
            }
            return .failed
        }
    }

    func setLive(_ item: Item, value: Value) async {
        guard isAvailable(item.id), !busy else { return }
        busy = true
        let session = generation
        defer { if generation == session { busy = false } }
        do {
            let result: LiveResult = try await request("control.set", LiveParameters(control: item.id, value: value),
                                                       check: { self.isAvailable(item.id) })
            try checkSession(session, cancel: false)
            if item.type == "toggle" {
                guard case .toggle = result.value else { throw LinkError.malformed }
                stale.remove(item.id)
            } else if item.type == "choice" {
                guard item.choices?.contains(result.value) == true else { throw LinkError.malformed }
                stale.remove(item.id)
            }
            values[item.id] = result.value
        } catch is CancellationError {
            return
        } catch {
            if generation == session { report(error) }
        }
    }
}
