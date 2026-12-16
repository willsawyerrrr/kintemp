import CoreBluetooth
import Foundation

/// CoreBluetooth implementation of `ThermometerClient`. Keeps a pending
/// connect with state restoration and runs the read-only sync routine on every
/// connection. Its only write is the enabled-slot mask to the profile command characteristic; it never
/// sends the select command or pops the queue.
final class CoreThermometerClient: NSObject, ThermometerClient {
    let events: AsyncStream<ThermometerEvent>

    private static let restoreIdentifier = "dev.willsawyerrrr.kintemp.central"
    private static let peripheralKey = "thermometerPeripheralID"
    private static let pendingSlotsKey = "pendingSlotEdits"

    private let continuation: AsyncStream<ThermometerEvent>.Continuation
    private let now: () -> Date
    private let defaults: UserDefaults
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var characteristics: [CBUUID: CBCharacteristic] = [:]
    private var servicesPending = 0
    private var attributor = ReadingAttributor()
    private var polling = false
    private var liveQueue: [TemperatureMeasurement] = []
    /// The mask just written and the edits it carries, until the read-back resolves them.
    private var inFlight: (mask: EnabledSlotMask, edits: [Int: Bool])?
    /// Spans the connection's sync routine, from connecting until the queue poll finishes.
    private var syncSpan: OperationSpan?
    /// Spans the enabled-slot mask write in flight, until its read-back resolves it.
    private var maskSpan: OperationSpan?
    private var syncedRecords = 0
    private var syncedReadings = 0

    private let temperatureUUID = CBUUID(string: ThermoCare.temperatureMeasurement)
    private let queueUUID = CBUUID(string: ThermoCare.queueHead)
    private let profileUUID = CBUUID(string: ThermoCare.currentProfile)
    private let clockUUID = CBUUID(string: ThermoCare.clock)
    private let commandUUID = CBUUID(string: ThermoCare.profileCommand)
    private let enabledSlotsUUID = CBUUID(string: ThermoCare.enabledSlots)

    /// Slot edits awaiting a successful write; a later edit of a slot replaces an earlier one.
    private var pendingEdits: [Int: Bool] {
        get {
            let stored = defaults.dictionary(forKey: Self.pendingSlotsKey) as? [String: Bool] ?? [:]
            return Dictionary(uniqueKeysWithValues: stored.compactMap { key, value in Int(key).map { ($0, value) } })
        }
        set { defaults.set(Dictionary(uniqueKeysWithValues: newValue.map { (String($0.key), $0.value) }), forKey: Self.pendingSlotsKey) }
    }

    init(now: @escaping () -> Date = Date.init, defaults: UserDefaults = .standard) {
        var continuation: AsyncStream<ThermometerEvent>.Continuation!
        events = AsyncStream { continuation = $0 }
        self.continuation = continuation
        self.now = now
        self.defaults = defaults
        super.init()
    }

    func start() {
        guard central == nil else { return }
        central = CBCentralManager(
            delegate: self, queue: .main,
            options: [CBCentralManagerOptionRestoreIdentifierKey: Self.restoreIdentifier])
    }

    func setSlot(_ slot: Int, enabled: Bool) {
        guard EnabledSlotMask.slotRange.contains(slot), enabled || slot != Profile.guestSlot else { return }
        pendingEdits[slot] = enabled
        log("queued slot \(slot) \(enabled ? "on" : "off")")
        readEnabledSlots()
    }

    private func readEnabledSlots() {
        guard inFlight == nil, let peripheral, peripheral.state == .connected,
            let mask = characteristics[enabledSlotsUUID]
        else { return }
        peripheral.readValue(for: mask)
    }

    /// Writes `read` with the pending edits applied, if there are any, and reads the mask back to verify.
    private func writeEdits(onto read: EnabledSlotMask, _ peripheral: CBPeripheral) {
        let edits = pendingEdits
        guard !edits.isEmpty, inFlight == nil, let command = characteristics[commandUUID] else { return }
        let target = read.applying(edits)
        guard target != read else {
            pendingEdits = [:]
            return
        }
        guard target.isWritable else {
            Log.bluetooth.error("Enabled-slot mask not writable")
            return log("mask not writable \(target.hex)")
        }
        inFlight = (target, edits)
        maskSpan = OperationSpan(
            "thermometer.slot_mask.write", kind: .client, attributes: ["thermometer.slots.edited": .int(edits.count)])
        log("write mask \(target.hex)")
        peripheral.writeValue(target.payload, for: command, type: .withResponse)
    }

    /// Clears the edits `inFlight` carried if the thermometer now holds its mask.
    private func verify(_ read: EnabledSlotMask) {
        guard let (mask, edits) = inFlight else { return }
        inFlight = nil
        guard read == mask else {
            endMaskWrite("mismatch", failed: true)
            Log.bluetooth.warning("Enabled-slot mask mismatch after write")
            return log("mask mismatch \(read.hex)")
        }
        pendingEdits = pendingEdits.filter { edits[$0.key] != $0.value }
        endMaskWrite("verified")
        Log.bluetooth.info("Enabled-slot mask verified", attributes: ["slots.edited": .int(edits.count)])
        log("mask verified")
        if !pendingEdits.isEmpty { readEnabledSlots() }
    }

    private func endMaskWrite(_ outcome: String, failed: Bool = false, error: Error? = nil) {
        maskSpan?.end(outcome: outcome, failed: failed, error: error)
        maskSpan = nil
    }

    /// Ends the sync span, if one is open, with the readings and records it attributed.
    private func endSync(_ outcome: String, failed: Bool = false, error: Error? = nil) {
        syncSpan?.set("thermometer.records", .int(syncedRecords))
        syncSpan?.set("thermometer.readings", .int(syncedReadings))
        syncSpan?.end(outcome: outcome, failed: failed, error: error)
        syncSpan = nil
    }

    private func log(_ message: String) { continuation.yield(.log(message)) }
    private func set(_ state: ConnectionState) {
        Log.bluetooth.info("Connection state", attributes: ["state": .string("\(state)")])
        continuation.yield(.state(state))
    }

    /// Logs a characteristic value that failed to parse, without its bytes, which can hold a reading.
    private func malformed(_ kind: String, _ data: Data) {
        Log.bluetooth.warning("Malformed \(kind)", attributes: ["bytes": .int(data.count)])
    }

    private func connectIfPossible() {
        guard central.state == .poweredOn else { return }
        if peripheral == nil,
            let id = defaults.string(forKey: Self.peripheralKey).flatMap(UUID.init(uuidString:)),
            let known = central.retrievePeripherals(withIdentifiers: [id]).first
        {
            adopt(known)
        }
        guard let peripheral else {
            central.scanForPeripherals(withServices: [CBUUID(string: ThermoCare.healthThermometerService)])
            set(.waiting)
            log("scanning")
            return
        }
        switch peripheral.state {
        case .connected:
            didConnect(peripheral)
        case .connecting:
            set(.connecting)
        default:
            central.connect(peripheral)
            set(.waiting)
            log("pending connect")
        }
    }

    private func adopt(_ peripheral: CBPeripheral) {
        self.peripheral = peripheral
        peripheral.delegate = self
        defaults.set(peripheral.identifier.uuidString, forKey: Self.peripheralKey)
    }

    private func didConnect(_ peripheral: CBPeripheral) {
        endSync("reconnected", failed: true)
        endMaskWrite("reconnected", failed: true)
        syncSpan = OperationSpan("thermometer.sync")
        syncedRecords = 0
        syncedReadings = 0
        set(.connecting)
        Log.bluetooth.info("Thermometer connected")
        log("connected")
        characteristics = [:]
        liveQueue = []
        polling = false
        inFlight = nil
        peripheral.discoverServices([
            CBUUID(string: ThermoCare.healthThermometerService), CBUUID(string: ThermoCare.currentTimeService),
        ])
    }

    private func startSync(_ peripheral: CBPeripheral) {
        guard let clock = characteristics[clockUUID], characteristics[queueUUID] != nil,
            characteristics[temperatureUUID] != nil, characteristics[profileUUID] != nil
        else {
            Log.bluetooth.error("Thermometer missing characteristics")
            endSync("missing_characteristics", failed: true)
            log("missing characteristics")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        syncSpan?.event("characteristics.discovered")
        peripheral.readValue(for: clock)
    }

    private func publish(_ update: ReadingAttributor.Update, _ peripheral: CBPeripheral) {
        if !update.readings.isEmpty {
            syncedReadings += update.readings.count
            Log.bluetooth.info("Readings received", attributes: ["count": .int(update.readings.count)])
        }
        for reading in update.readings { continuation.yield(.reading(reading)) }
        for measurement in update.needsCurrentProfile {
            liveQueue.append(measurement)
            if let profile = characteristics[profileUUID] { peripheral.readValue(for: profile) }
        }
    }

    private func pollQueue(_ peripheral: CBPeripheral) {
        guard let queue = characteristics[queueUUID] else { return }
        peripheral.readValue(for: queue)
    }
}

extension CoreThermometerClient: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn: connectIfPossible()
        case .unauthorized: set(.unauthorized)
        default: set(.bluetoothOff)
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState state: [String: Any]) {
        guard let restored = (state[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first else { return }
        adopt(restored)
        Log.bluetooth.info("Thermometer restored")
        log("restored")
    }

    func centralManager(
        _ central: CBCentralManager, didDiscover discovered: CBPeripheral,
        advertisementData: [String: Any], rssi RSSI: NSNumber
    ) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? discovered.name ?? ""
        guard name.uppercased().contains(ThermoCare.advertisedName) else { return }
        central.stopScan()
        adopt(discovered)
        connectIfPossible()
    }

    func centralManager(_ central: CBCentralManager, didConnect connected: CBPeripheral) {
        didConnect(connected)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral disconnected: CBPeripheral, error: Error?) {
        Log.bluetooth.info("Thermometer disconnected", attributes: Log.exceptionAttributes(scrubbing: error))
        endSync("disconnected", failed: true, error: error)
        endMaskWrite("disconnected", failed: true, error: error)
        log("disconnected \(error?.localizedDescription ?? "")")
        polling = false
        connectIfPossible()
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect failed: CBPeripheral, error: Error?) {
        Log.bluetooth.error("Thermometer connection failed", cause: error)
        log("connect failed \(error?.localizedDescription ?? "")")
        connectIfPossible()
    }
}

extension CoreThermometerClient: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let services = peripheral.services ?? []
        servicesPending = services.count
        if services.isEmpty { startSync(peripheral) }
        for service in services { peripheral.discoverCharacteristics(nil, for: service) }
    }

    func peripheral(
        _ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?
    ) {
        for characteristic in service.characteristics ?? [] { characteristics[characteristic.uuid] = characteristic }
        servicesPending -= 1
        if servicesPending == 0 { startSync(peripheral) }
    }

    func peripheral(
        _ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?
    ) {
        if let error {
            Log.bluetooth.error("Temperature subscription failed", cause: error)
            log("subscribe failed \(error.localizedDescription)")
        } else if characteristic.uuid == temperatureUUID, characteristic.isNotifying {
            set(.connected)
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?
    ) {
        guard characteristic.uuid == commandUUID else { return }
        if let error {
            inFlight = nil
            endMaskWrite("write_failed", error: error)
            Log.bluetooth.error("Enabled-slot mask write failed", cause: error)
            return log("mask write failed \(error.localizedDescription)")
        }
        if let mask = characteristics[enabledSlotsUUID] { peripheral.readValue(for: mask) }
    }

    func peripheral(
        _ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?
    ) {
        guard let syncSpan else { return didUpdateValue(peripheral, characteristic, error) }
        syncSpan.withCurrent { didUpdateValue(peripheral, characteristic, error) }
    }

    private func didUpdateValue(_ peripheral: CBPeripheral, _ characteristic: CBCharacteristic, _ error: Error?) {
        if let error {
            Log.bluetooth.error(
                "Characteristic read failed", cause: error,
                attributes: ["characteristic": .string(characteristic.uuid.uuidString)])
            log("error on \(characteristic.uuid): \(error.localizedDescription)")
            if characteristic.uuid == clockUUID || (characteristic.uuid == queueUUID && polling) {
                endSync("read_failed", error: error)
            }
            return
        }
        let data = characteristic.value ?? Data()
        switch characteristic.uuid {
        case clockUUID:
            guard data.count == 4 else {
                malformed("clock", data)
                endSync("malformed_clock", failed: true)
                return log("bad clock \(data.hex)")
            }
            let clock = Double(data.uint32BE(at: 0))
            let offset = now().timeIntervalSince1970.rounded() - clock
            log("clock \(Int(clock)) offset \(Int(offset))s")
            syncSpan?.event("clock.read")
            attributor.beginSession(clockOffset: offset)
            polling = true
            pollQueue(peripheral)
            readEnabledSlots()
            if let temperature = characteristics[temperatureUUID] {
                peripheral.setNotifyValue(true, for: temperature)
            }
        case queueUUID:
            guard let read = QueueRead(data) else {
                malformed("record", data)
                log("bad record \(data.hex)")
                guard polling else { return }
                polling = false
                publish(attributor.finishPolling(), peripheral)
                return endSync("malformed_record", failed: true)
            }
            if case .record(let record) = read {
                if polling { syncedRecords += 1 }
                log("record ts=\(record.timestamp) idx=\(record.index) profile=\(record.profile)")
            }
            guard polling else { return }
            let (keepPolling, update) = attributor.observe(read)
            publish(update, peripheral)
            if keepPolling {
                pollQueue(peripheral)
            } else {
                polling = false
                endSync("completed")
                log("queue empty")
            }
        case enabledSlotsUUID:
            guard let mask = EnabledSlotMask(data) else {
                if inFlight != nil { endMaskWrite("malformed", failed: true) }
                inFlight = nil
                malformed("mask", data)
                return log("bad mask \(data.hex)")
            }
            if inFlight != nil { verify(mask) } else { writeEdits(onto: mask, peripheral) }
            continuation.yield(.enabledSlots(mask, pending: pendingEdits))
        case temperatureUUID:
            guard let measurement = TemperatureMeasurement(data) else {
                malformed("indication", data)
                return log("bad indication \(data.hex)")
            }
            log("indication \(String(format: "%.1f", measurement.celsius)) ts=\(measurement.timestamp)")
            publish(attributor.receive(measurement, at: now().timeIntervalSince1970), peripheral)
        case profileUUID:
            guard data.count == 2, !liveQueue.isEmpty else {
                malformed("profile", data)
                return log("bad profile \(data.hex)")
            }
            let measurement = liveQueue.removeFirst()
            let profile = Int(data.uint16BE(at: 0))
            log("live profile \(profile)")
            if let reading = attributor.completeLive(measurement, profile: profile) {
                continuation.yield(.reading(reading))
            }
        default:
            break
        }
    }
}
