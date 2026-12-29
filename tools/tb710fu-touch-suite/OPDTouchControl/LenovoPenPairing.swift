// The user selects an advertised pen. CoreBluetooth owns the connection and
// macOS owns the pairing dialog and bond. Never store an address or pen ID.
import AppKit
import Combine
import CoreBluetooth
import SwiftUI

@MainActor
private final class LenovoPenConnection: NSObject, ObservableObject,
                                         @preconcurrency CBCentralManagerDelegate,
                                         @preconcurrency CBPeripheralDelegate {
    struct Candidate: Identifiable {
        let peripheral: CBPeripheral
        let name: String
        let rssi: Int
        var id: UUID { peripheral.identifier }
    }

    @Published private(set) var candidates: [Candidate] = []
    @Published private(set) var message = "把笔吸在充电位置，开启蓝牙后查找。"
    @Published private(set) var active = false {
        didSet {
            if oldValue != active { TBPenBattery.shared.setPairingActive(active) }
        }
    }
    @Published private(set) var needsBluetoothAccess = false
    private var manager: CBCentralManager?
    private var target: CBPeripheral?
    private var timeout: DispatchWorkItem?
    private var pairingRequested = false
    private var hid: CBService?
    private let infoID = CBUUID(string: "180A")
    private let pnpID = CBUUID(string: "2A50")
    private let hidID = CBUUID(string: "1812")
    private let reportMap = CBUUID(string: "2A4B")

    func search() {
        guard !active else { return }
        let access = CBManager.authorization
        if access == .denied || access == .restricted {
            explainBluetoothAccess(access)
            return
        }
        // Let CoreBluetooth present the system prompt on first use.
        needsBluetoothAccess = false
        active = true
        message = "等待蓝牙就绪…"
        manager = CBCentralManager(delegate: self, queue: .main)
        deadline(30, "未找到原装笔。请检查磁吸位置、电量和系统蓝牙设置。")
    }

    private func endPairingMode() {
        guard pairingRequested else { return }
        pairingRequested = false
        _ = OPDTelemetryBridge.setPenPairing(false)
    }

    func screenDidSleep() {
        if active && target == nil { cancel() }
    }

    func cancel(_ text: String = "已停止。") {
        endPairingMode()
        timeout?.cancel()
        timeout = nil
        manager?.stopScan()
        target?.delegate = nil
        if let target { manager?.cancelPeripheralConnection(target) }
        manager?.delegate = nil
        manager = nil
        target = nil
        hid = nil
        candidates = []
        active = false
        needsBluetoothAccess = false
        message = text
    }

    private func explainBluetoothAccess(_ access: CBManagerAuthorization) {
        cancel(access == .restricted
            ? "系统限制了触控中心的蓝牙访问，无法扫描。请检查「隐私与安全性 → 蓝牙」中的限制。"
            : "触控中心没有蓝牙权限，尚未开始扫描。请在「隐私与安全性 → 蓝牙」中允许访问，再点「查找原装笔」。")
        needsBluetoothAccess = true
    }

    private func deadline(_ seconds: Int, _ text: String) {
        timeout?.cancel()
        let task = DispatchWorkItem { [weak self] in self?.cancel(text) }
        timeout = task
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds), execute: task)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === manager else { return }
        switch central.state {
        case .poweredOn:
            guard target == nil, !central.isScanning else { return }
            guard CBManager.authorization == .allowedAlways else {
                explainBluetoothAccess(CBManager.authorization)
                return
            }
            if !pairingRequested {
                pairingRequested = OPDTelemetryBridge.setPenPairing(true)
            }
            message = "正在查找原装笔，请选择自己的设备。"
            central.scanForPeripherals(withServices: nil)
        case .unknown: break
        case .unauthorized: explainBluetoothAccess(CBManager.authorization)
        case .poweredOff: cancel("请先开启系统蓝牙。")
        default: cancel("蓝牙暂不可用，请在系统设置中检查。")
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard central === manager, central.isScanning, target == nil,
              (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue != false,
              let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name,
              name == "Lenovo Tab Pen Pro" || name == "Lenovo Tab Pen Pro 2",
              !candidates.contains(where: { $0.id == peripheral.identifier }) else { return }
        candidates.append(Candidate(peripheral: peripheral, name: name, rssi: RSSI.intValue))
        deadline(30, "选择超时，请重新查找。")
    }

    func connect(_ pen: Candidate) {
        guard let manager, manager.state == .poweredOn, target == nil,
              candidates.contains(where: { $0.peripheral === pen.peripheral }) else { return }
        manager.stopScan()
        endPairingMode()
        candidates = []
        target = pen.peripheral
        pen.peripheral.delegate = self
        message = "正在连接 \(pen.name)。若系统弹出配对请求，请核对并确认。"
        deadline(60, "连接或配对超时。请在系统蓝牙设置中核对。")
        manager.connect(pen.peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central === manager, peripheral === target else { return }
        message = "蓝牙已连接，正在检查手写笔服务。"
        peripheral.discoverServices([infoID, hidID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        guard central === manager, peripheral === target else { return }
        cancel("无法连接手写笔，请在系统蓝牙设置中检查。")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        guard central === manager, peripheral === target else { return }
        cancel("手写笔已断开。")
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === target else { return }
        guard error == nil else { return systemPairing() }
        hid = peripheral.services?.first { $0.uuid == hidID }
        if let info = peripheral.services?.first(where: { $0.uuid == infoID }) {
            peripheral.discoverCharacteristics([pnpID], for: info)
        } else {
            checkHID(peripheral)
        }
    }

    private func checkHID(_ peripheral: CBPeripheral) {
        // macOS may reserve HID services for the system Bluetooth stack.
        guard let hid else { return systemPairing() }
        peripheral.discoverCharacteristics([reportMap], for: hid)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        guard peripheral === target else { return }
        let info = service.uuid == infoID
        let uuid = info ? pnpID : reportMap
        guard error == nil,
              let field = service.characteristics?.first(where: { $0.uuid == uuid }),
              field.properties.contains(.read) else {
            if info && error == nil { checkHID(peripheral) } else { systemPairing() }
            return
        }
        // Reading an encryption-required HID report map lets macOS initiate
        // pairing. There is no write of a PIN or vendor-specific command.
        message = "请留意系统配对提示，只确认自己的手写笔。"
        peripheral.readValue(for: field)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard peripheral === target else { return }
        guard error == nil, let data = characteristic.value, !data.isEmpty else {
            return systemPairing()
        }
        if characteristic.uuid == pnpID {
            // Bluetooth PnP ID, USB vendor namespace. Version bytes are variable.
            guard data.count == 7, data.starts(with: [0x02, 0xef, 0x17, 0xa1, 0x61]) else {
                return cancel("设备标识与原装振动笔不符，已停止连接。")
            }
            checkHID(peripheral)
        } else if characteristic.uuid == reportMap {
            timeout?.cancel()
            message = "已连接并读取手写笔服务。配对是否已保存，请以系统蓝牙设置为准。"
        }
    }

    private func systemPairing() {
        timeout?.cancel()
        message = "蓝牙已连接，应用无法确认配对。请打开系统蓝牙设置，选择这支笔完成配对。"
    }
}

struct LenovoPenPairingView: View {
    let enabled: Bool
    @StateObject private var connection = LenovoPenConnection()

    var body: some View {
        Section("原装手写笔") {
            HStack {
                if connection.active {
                    Button("结束本次连接") { connection.cancel() }
                } else {
                    Button("查找原装笔") { connection.search() }
                        .disabled(!enabled)
                }
                Button("打开系统蓝牙设置") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
            ForEach(connection.candidates) { candidate in
                Button("连接 \(candidate.name)（\(candidate.rssi) dBm）") {
                    connection.connect(candidate)
                }
                .disabled(!enabled)
            }
            Text(enabled ? connection.message : "请先打开上方的“手写笔”开关。")
                .font(.caption)
                .foregroundStyle(.secondary)
            if enabled && connection.needsBluetoothAccess {
                Button("打开蓝牙隐私设置") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Bluetooth") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        }
        .onChange(of: enabled) { _, on in
            if !on { connection.cancel() }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)) { _ in
            connection.screenDidSleep()
        }
        .onDisappear { connection.cancel() }
    }
}
