import CoreBluetooth
import Foundation

public enum BLESourceState: Equatable, Sendable {
    case idle
    case unsupported
    case poweredOff
    case unauthorized
    case scanning
    case connecting
    case connected
    case disconnected
}

/// BLE central that discovers a GPS beacon and forwards coordinate notifications.
/// All delegate callbacks hop to the main actor before invoking handlers.
@MainActor
public final class BLELocationSource: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    public var onPacket: ((GPSPacket) -> Void)?
    public var onState: ((BLESourceState, String?) -> Void)?

    @Published public private(set) var state: BLESourceState = .idle
    @Published public private(set) var connectedName: String?
    @Published public private(set) var lastPacketAt: Date?
    @Published public private(set) var packetCount: Int = 0
    @Published public private(set) var lastError: String?

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var coordinateCharacteristic: CBCharacteristic?
    private var isEnabled = false
    private var reconnectTimer: Timer?

    public override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: nil)
    }

    public func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        if enabled {
            reconnectTimer?.invalidate()
            reconnectTimer = Timer.scheduledTimer(
                withTimeInterval: 5.0,
                repeats: true
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.isEnabled, self.peripheral == nil else { return }
                    self.scan()
                }
            }
            scan()
        } else {
            disconnect()
        }
    }

    private func scan() {
        guard isEnabled else { return }
        switch central.state {
        case .poweredOn:
            state = .scanning
            onState?(.scanning, nil)
            central.scanForPeripherals(
                withServices: [CBUUID(nsuuid: BLEGPSProtocol.serviceUUID)],
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
            )
        case .poweredOff:
            state = .poweredOff
            onState?(.poweredOff, "Bluetooth is off on this iPad.")
        case .unauthorized:
            state = .unauthorized
            onState?(.unauthorized, "Bluetooth permission denied.")
        case .unsupported:
            state = .unsupported
            onState?(.unsupported, "Bluetooth is not supported.")
        default:
            state = .idle
        }
    }

    private func disconnect() {
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        central.stopScan()
        if let peripheral {
            central.cancelPeripheralConnection(peripheral)
        }
        peripheral = nil
        coordinateCharacteristic = nil
        connectedName = nil
        state = .idle
        onState?(.idle, nil)
    }

    nonisolated public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            switch central.state {
            case .poweredOn:
                if self.isEnabled { self.scan() }
            case .poweredOff:
                self.state = .poweredOff
                self.onState?(.poweredOff, "Bluetooth is off on this iPad.")
            case .unauthorized:
                self.state = .unauthorized
                self.onState?(.unauthorized, "Bluetooth permission denied.")
            case .unsupported:
                self.state = .unsupported
                self.onState?(.unsupported, "Bluetooth is not supported.")
            default:
                break
            }
        }
    }

    nonisolated public func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        Task { @MainActor in
            guard self.isEnabled, self.peripheral == nil else { return }
            central.stopScan()
            peripheral.delegate = self
            self.peripheral = peripheral
            self.connectedName = peripheral.name ?? advertisementData[CBAdvertisementDataLocalNameKey] as? String
            self.state = .connecting
            self.onState?(.connecting, nil)
            central.connect(peripheral, options: nil)
        }
    }

    nonisolated public func centralManager(
        _ central: CBCentralManager,
        didConnect peripheral: CBPeripheral
    ) {
        Task { @MainActor in
            guard peripheral == self.peripheral else { return }
            self.state = .connected
            self.onState?(.connected, nil)
            peripheral.discoverServices([CBUUID(nsuuid: BLEGPSProtocol.serviceUUID)])
        }
    }

    nonisolated public func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        Task { @MainActor in
            self.state = .disconnected
            self.peripheral = nil
            self.lastError = error?.localizedDescription
            self.onState?(.disconnected, self.lastError)
        }
    }

    nonisolated public func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        Task { @MainActor in
            guard peripheral == self.peripheral else { return }
            self.state = .disconnected
            self.peripheral = nil
            self.coordinateCharacteristic = nil
            self.connectedName = nil
            self.lastError = error?.localizedDescription
            self.onState?(.disconnected, self.lastError)
        }
    }

    nonisolated public func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverServices error: Error?
    ) {
        Task { @MainActor in
            if let error {
                self.lastError = error.localizedDescription
                self.onState?(.disconnected, self.lastError)
                return
            }
            guard let service = peripheral.services?.first(where: {
                $0.uuid == CBUUID(nsuuid: BLEGPSProtocol.serviceUUID)
            }) else {
                self.lastError = "GPS service not found on beacon."
                self.onState?(.disconnected, self.lastError)
                return
            }
            peripheral.discoverCharacteristics(
                [CBUUID(nsuuid: BLEGPSProtocol.coordinateUUID)],
                for: service
            )
        }
    }

    nonisolated public func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        Task { @MainActor in
            if let error {
                self.lastError = error.localizedDescription
                self.onState?(.disconnected, self.lastError)
                return
            }
            guard let characteristic = service.characteristics?.first(where: {
                $0.uuid == CBUUID(nsuuid: BLEGPSProtocol.coordinateUUID)
            }) else {
                self.lastError = "Coordinate characteristic not found."
                self.onState?(.disconnected, self.lastError)
                return
            }
            self.coordinateCharacteristic = characteristic
            peripheral.setNotifyValue(true, for: characteristic)
        }
    }

    nonisolated public func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        Task { @MainActor in
            if let error {
                self.lastError = error.localizedDescription
                self.onState?(.disconnected, self.lastError)
                return
            }
            if characteristic.isNotifying {
                self.state = .connected
                self.onState?(.connected, nil)
            }
        }
    }

    nonisolated public func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard let data = characteristic.value, let packet = GPSPacket(data: data) else { return }
        Task { @MainActor in
            self.lastPacketAt = Date()
            self.packetCount += 1
            self.onPacket?(packet)
        }
    }
}
