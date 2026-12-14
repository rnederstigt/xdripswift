import CoreBluetooth
import Foundation

/// State for one Watch transmitter, accessed on its Bluetooth central queue.
struct DirectWatchLibre2Recovery {
    enum Phase {
        case idle
        case saved(KnownAttempt)
        case awaitingDiscovery(retryAt: ContinuousClock.Instant?)
        case discovery(Discovery)
    }

    var phase: Phase
    var resumingRetries: Int? = nil
    // Keep an expired candidate fenced until it is safely readmitted.
    var cancelledCandidate: CancelledCandidate? = nil

    struct Candidate {
        let peripheral: CBPeripheral
        let deadline: ContinuousClock.Instant
        let forgetDeviceOnTimeout: Bool
    }

    struct CancellationChecks {
        private var remaining = 3
        private(set) var nextAt: ContinuousClock.Instant? = .now + .seconds(3)

        mutating func recordCheck(at now: ContinuousClock.Instant) {
            guard let nextAt, now >= nextAt else { return }
            remaining -= 1
            self.nextAt = remaining > 0 ? now + .seconds(3) : nil
        }
    }

    struct Discovery {
        var endsAt: ContinuousClock.Instant?
        var candidate: Candidate?
        var attributesScan = false
    }

    struct KnownAttempt {
        enum Phase {
            case pending(until: ContinuousClock.Instant)
            case cancelling(CancellationChecks)
            case unavailableHandle
        }

        let attempt = UUID()
        let peripheralID: UUID
        let retries: Int
        var phase: Phase
    }

    struct CancelledCandidate {
        let attempt = UUID()
        let central: CBCentralManager
        let peripheral: CBPeripheral
        // Retain the identity after cancellation to fence late callbacks until readmission.
        var checks: CancellationChecks?
    }
}

extension DirectWatchLibre2DiagnosticTransmitter {
    func continueFilteredDiscovery(at now: ContinuousClock.Instant = .now, afterCancellation: Bool = false) {
        if let deadline = discovery?.endsAt, now >= deadline, let activeCentral {
            activeCentral.stopScan()
            enqueueLog("BLE FDE3 recovery window expired; restarting discovery")
            recovery.phase = .awaitingDiscovery(retryAt: .now + .seconds(1))
            startFilteredDiscovery()
            return
        }
        if !afterCancellation, case .awaitingDiscovery = recovery.phase {
            recovery.phase = .awaitingDiscovery(retryAt: .now + .seconds(1))
        }
        if startFilteredDiscovery(), afterCancellation {
            enqueueLog("BLE FDE3 discovery resumed after cancellation")
        }
    }

    // MARK: - Radio replacement

    func canPrepareReset(_ reset: RecoveryReset) -> Bool {
        assertOnCentral()
        guard isBluetoothAvailable else { return false }
        let ready = readyReplacement(at: .now)
        if case let (.discover(attempt, _), .discover(current, _)?) = (reset, ready) { return attempt == current }
        return reset == ready
    }

    func readyReplacement(at now: ContinuousClock.Instant) -> RecoveryReset? {
        if let saved = knownRecovery {
            guard peripheralID == saved.peripheralID else { return nil }
            let state = getConnectionStatus()
            switch saved.phase {
            case .unavailableHandle where state == nil:
                break
            case .cancelling(let checks) where state == .disconnected || checks.nextAt == nil:
                if saved.retries < 2 {
                    if saved.retries == 0, state == .disconnected { return nil }
                    return .reconnectKnownPeripheral(attempt: saved.attempt, retries: saved.retries + 1)
                }
            default:
                return nil
            }
            return .discover(attempt: saved.attempt, continuingUntil: nil)
        }
        if hasDiscoveryWindow, let cancellation = recovery.cancelledCandidate,
                  let checks = cancellation.checks, checks.nextAt == nil, cancellation.peripheral.state != .disconnected {
            return .discover(attempt: cancellation.attempt, continuingUntil: (discovery?.endsAt).flatMap { $0 > now ? $0 : nil })
        }
        return nil
    }
}
