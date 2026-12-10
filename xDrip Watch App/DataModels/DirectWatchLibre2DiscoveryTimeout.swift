import CoreBluetooth
import Foundation

/// One diagnostic transmitter owns this state on its central queue.
final class DirectWatchLibre2DiscoveryTimeout {
    fileprivate struct Candidate {
        let id = UUID()
        let peripheral: CBPeripheral
        let timeout: DirectWatchTestRequest.DiscoveryConnectTimeout
        let deadline: ContinuousClock.Instant
        let forgetDeviceOnTimeout: Bool
    }

    var selection: DirectWatchTestRequest.DiscoveryConnectTimeout
    // Scan submission survives changes to the adapter's connection-origin diagnostics.
    var scanSubmitted = false
    fileprivate var candidate: Candidate?
    weak var expiredCandidate: CBPeripheral?

    init(selection: DirectWatchTestRequest.DiscoveryConnectTimeout) {
        self.selection = selection
    }
}

extension DirectWatchLibre2DiagnosticTransmitter {
    func setDiscoveryConnectTimeout(_ timeout: DirectWatchTestRequest.DiscoveryConnectTimeout) {
        assertOnCentral()
        discoveryTimeout.selection = timeout
    }

    func cancelDiscoveryConnectTimeout() {
        assertOnCentral()
        discoveryTimeout.candidate = nil
    }

    /// Marks a possible attempt before stock discovery, which can call its connect delegate inline.
    func armDiscoveryConnectTimeout(
        for peripheral: CBPeripheral, timeout: DirectWatchTestRequest.DiscoveryConnectTimeout
    ) -> UUID {
        let candidate = DirectWatchLibre2DiscoveryTimeout.Candidate(
            peripheral: peripheral, timeout: timeout, deadline: ContinuousClock.now + .seconds(timeout.rawValue),
            forgetDeviceOnTimeout: deviceAddress != peripheral.identifier.uuidString
        )
        discoveryTimeout.candidate = candidate
        return candidate.id
    }

    func finishDiscoveryAdmission(_ attemptID: UUID?, admitted: Bool, on central: CBCentralManager) {
        guard let attemptID, let candidate = discoveryTimeout.candidate, candidate.id == attemptID else { return }
        guard admitted else {
            cancelDiscoveryConnectTimeout()
            return
        }
        // Longer selections replace stock's five-second timer on the same queue.
        cancelConnectionTimer()
        runOnCentralQueue(after: TimeInterval(candidate.timeout.rawValue)) { [weak self, weak central] in
            guard let self, let central, let candidate = self.discoveryTimeout.candidate, candidate.id == attemptID else { return }
            self.expireDiscoveryCandidate(candidate, on: central)
        }
    }

    private func expireDiscoveryCandidate(_ candidate: DirectWatchLibre2DiscoveryTimeout.Candidate, on central: CBCentralManager) {
        cancelDiscoveryConnectTimeout()
        guard central === discoveryManager, central.delegate === self, central.state == .poweredOn,
              ownsPeripheral(candidate.peripheral) else { return }
        discoveryTimeout.expiredCandidate = candidate.peripheral
        enqueueLog("BLE FDE3 connection timed out after \(candidate.timeout.rawValue) seconds")
        stopConnectAndRestartScanning(forgetDeviceOnTimeout: candidate.forgetDeviceOnTimeout)
    }

    func canHandleConnectionCallback(_ peripheral: CBPeripheral, on central: CBCentralManager, isConnect: Bool) -> Bool {
        guard central === discoveryManager else { return true }
        if peripheral === discoveryTimeout.expiredCandidate {
            guard isConnect else { return false }
            central.cancelPeripheralConnection(peripheral)
            enqueueLog("BLE ignored late connect for expired FDE3 candidate")
            return false
        }
        guard let candidate = discoveryTimeout.candidate else { return true }
        guard peripheral === candidate.peripheral, ownsPeripheral(peripheral) else { return false }
        // A queued callback can run before the timeout block when watchOS resumes us.
        guard ContinuousClock.now < candidate.deadline else {
            expireDiscoveryCandidate(candidate, on: central)
            return false
        }
        if isConnect {
            guard peripheral.state == .connected else { return false }
            cancelDiscoveryConnectTimeout()
        }
        return true
    }

    func canHandleDisconnectCallback(_ peripheral: CBPeripheral, on central: CBCentralManager) -> Bool {
        guard central === discoveryManager else { return true }
        if let candidate = discoveryTimeout.candidate {
            guard peripheral === candidate.peripheral, ownsPeripheral(peripheral), peripheral.state == .disconnected else { return false }
            cancelDiscoveryConnectTimeout()
        }
        return peripheral !== discoveryTimeout.expiredCandidate || getConnectionStatus() == nil
    }
}
