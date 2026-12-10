import CoreData
import WatchConnectivity

/// Owns live Watch testing commands and the phone's per-Watch BLE probe choices.
@MainActor final class DirectWatchTestingPhone {
    enum SelectedSensor {
        case singleLink(NSManagedObjectID, supportsDiscoveryConnectTimeout: Bool)
        case dualLink(binding: @MainActor () -> DirectWatchConnectionIdentity?)

        var supportsDiscoveryConnectTimeout: Bool {
            if case .singleLink(_, let supported) = self { return supported }
            return false
        }
    }

    struct Controls {
        struct Target: Equatable {
            let scope: DirectWatchTestRequest.Scope
            let watchDirectory: URL
            let selection: UUID
            let recovery: UUID?
        }

        struct Snapshot {
            let target: Target
            let location: DirectWatchTestLocation.Report?
            let canSend: Bool
            let bleProbe: BLEProbeStatus
            let discoveryConnectTimeout: DirectWatchTestRequest.DiscoveryConnectTimeout?
        }

        let supportsDiscoveryConnectTimeout: Bool
        let snapshot: @MainActor () -> Snapshot?
        let run: @MainActor (DirectWatchTestRequest.Action, Target) async -> DirectWatchTestRequest.Reply.Result?
        enum BLEProbeStatus {
            case off, arming, waiting, received(Date), openWatch, unavailable

            var isOn: Bool {
                switch self {
                case .arming, .waiting, .received: return true
                case .off, .openWatch, .unavailable: return false
                }
            }
        }

        let setBLEProbe: @MainActor (Bool, Target) -> Void

        init(sensor: SelectedSensor, phone: @escaping @MainActor () -> DirectWatchTestingPhone?) {
            supportsDiscoveryConnectTimeout = sensor.supportsDiscoveryConnectTimeout
            snapshot = { phone()?.snapshot(for: sensor) }
            run = { await phone()?.runWatchTest($0, target: $1, device: sensor) }
            setBLEProbe = { phone()?.setWatchBLEProbe($0, target: $1, device: sensor) }
        }
    }

    private struct PendingWatchTest {
        let id: UUID
        let action: DirectWatchTestRequest.Action
        let timeout: Task<Void, Never>
        let continuation: CheckedContinuation<[String: Any]?, Never>
    }

    private struct SavedWatchBLEProbe: Codable, Equatable {
        let scope: DirectWatchTestRequest.Scope
        let generation: UUID
        // A saved record with no service is an Off command awaiting acknowledgment.
        let serviceID: UUID?
    }

    private var pendingWatchTest: PendingWatchTest?
    private var latestWatchTestReport: (target: Controls.Target, report: DirectWatchTestLocation.Report)?
    private var confirmedDiscoveryConnectTimeout: (
        target: Controls.Target, value: DirectWatchTestRequest.DiscoveryConnectTimeout
    )?
    private var watchBLEProbe: (target: Controls.Target, serviceID: UUID, status: Controls.BLEProbeStatus)?
    private var lastWatchBLEProbeStopAttempt: (target: Controls.Target, generation: UUID, startedAt: TimeInterval)?
    private let session: WCSession
    private let singleLink: DirectWatchSingleLinkPhoneCoordinator
    private let activeSensorStartDate: @MainActor () -> Date?
    private let logBLEProbe: (String) -> Void
    private lazy var phoneBLEProbe = DirectWatchBLEProbe.Phone(log: logBLEProbe)

    init(
        session: WCSession, singleLink: DirectWatchSingleLinkPhoneCoordinator,
        activeSensorStartDate: @escaping @MainActor () -> Date?, logBLEProbe: @escaping (String) -> Void
    ) {
        self.session = session
        self.singleLink = singleLink
        self.activeSensorStartDate = activeSensorStartDate
        self.logBLEProbe = logBLEProbe
    }

    /// The delegate captures the source before dispatching to the main actor.
    func receiveLocationReport(
        _ payload: [String: Any], receivedAt: Date,
        fence: DirectWatchSingleLinkPhoneCoordinator.SingleLinkFence, directory: URL?
    ) {
        guard let report = DirectWatchTestLocation.Report.decode(payload, receivedAt: receivedAt),
              let target = watchTestTarget(), target.watchDirectory == directory,
              target.selection == fence.selection, target.recovery == fence.recovery,
              recordWatchTestReport(report, for: target),
              let attempt = lastWatchBLEProbeStopAttempt, attempt.target == target,
              pendingWatchTest == nil,
              ProcessInfo.processInfo.systemUptime - attempt.startedAt >= DirectWatchCollectionPolicy.liveSyncReplyTimeout
        else { return }
        // A fresh live status after the reply window permits one retry for this collection scope.
        lastWatchBLEProbeStopAttempt = nil
        refreshWatchBLEProbe()
    }

    func snapshot(for device: SelectedSensor) -> Controls.Snapshot? {
        refreshWatchBLEProbe()
        guard let target = watchTestTarget(for: device) else { return nil }
        let location = latestWatchTestReport.flatMap { $0.target == target ? $0.report : nil }
        var bleProbe = watchBLEProbe.flatMap { $0.target == target ? $0.status : nil } ?? .off
        if case .waiting = bleProbe, let receipt = phoneBLEProbe.lastReceiptAt { bleProbe = .received(receipt) }
        let discoveryConnectTimeout = confirmedDiscoveryConnectTimeout.flatMap { $0.target == target ? $0.value : nil }
        return .init(target: target, location: location, canSend: session.isReachable && pendingWatchTest == nil,
                     bleProbe: bleProbe, discoveryConnectTimeout: discoveryConnectTimeout)
    }

    private func watchTestTarget(for device: SelectedSensor? = nil) -> Controls.Target? {
        let fence = singleLink.handoffFenceSnapshot()
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled,
              let directory = session.watchDirectoryURL, directory.isFileURL else { return nil }

        let scope: DirectWatchTestRequest.Scope
        if case .singleLink(let peripheralID, _)? = device {
            guard let grant = singleLink.verifiedCollectingSingleLinkGrant(for: peripheralID) else { return nil }
            scope = .singleLink(grant.id)
        } else if let grant = singleLink.verifiedCollectingSingleLinkGrant() {
            guard device == nil else { return nil }
            scope = .singleLink(grant.id)
        } else {
            guard let configuration = DirectWatchSettings.configuration,
                  DirectWatchSettings.watchCollectionIsActive(for: configuration.transmitterID, family: configuration.transmitterFamily),
                  activeSensorStartDate() == configuration.sensorStartDate else { return nil }
            let connection = configuration.connectionIdentity
            if case .dualLink(let selectedBinding)? = device, selectedBinding() != connection { return nil }
            let control = DirectWatchSettings.collectionControl
            scope = .dualLink(connection: connection, sensorStart: configuration.sensorStartDate,
                              controlID: control?.connection == connection ? control?.id : nil)
        }
        guard singleLink.isCurrentFence(fence), session.activationState == .activated, session.watchDirectoryURL == directory else { return nil }
        return .init(scope: scope, watchDirectory: directory, selection: fence.selection, recovery: fence.recovery)
    }

    func runWatchTest(
        _ action: DirectWatchTestRequest.Action, target: Controls.Target, device: SelectedSensor? = nil
    ) async -> DirectWatchTestRequest.Reply.Result? {
        switch action {
        case .readDiscoveryConnectTimeout, .setDiscoveryConnectTimeout:
            guard device?.supportsDiscoveryConnectTimeout == true else { return nil }
        case .setLocation, .setBLEProbe:
            break
        }
        guard pendingWatchTest == nil, session.isReachable else { return nil }
        let sentAt = Date()
        let request = DirectWatchTestRequest(id: UUID(), scope: target.scope, action: action, sentAt: sentAt)
        let payload = request.payload
        guard !payload.isEmpty else { return nil }
        let response: [String: Any]? = await withCheckedContinuation { continuation in
            let eligible = pendingWatchTest == nil && watchTestTarget(for: device) == target
            let sent = eligible && singleLink.performIfCurrentFence((target.selection, target.recovery)) {
                guard session.activationState == .activated, session.isReachable,
                      session.watchDirectoryURL == target.watchDirectory else { return false }
                if case .setDiscoveryConnectTimeout = action { confirmedDiscoveryConnectTimeout = nil }
                let timeout = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(DirectWatchCollectionPolicy.liveSyncReplyTimeout)) }
                    catch { return }
                    self?.finishWatchTest(request.id, response: nil)
                }
                pendingWatchTest = .init(id: request.id, action: action, timeout: timeout, continuation: continuation)
                let complete: ([String: Any]?) -> Void = { [weak self] response in
                    DispatchQueue.main.async { self?.finishWatchTest(request.id, response: response) }
                }
                session.sendMessage(payload, replyHandler: { complete($0) }, errorHandler: { _ in complete(nil) })
                return true
            }
            if !sent { continuation.resume(returning: nil) }
        }
        guard let response, watchTestTarget(for: device) == target, let reply = request.reply(in: response) else { return nil }
        if let timeout = reply.discoveryConnectTimeout { confirmedDiscoveryConnectTimeout = (target, timeout) }
        recordWatchTestReport(reply.report, for: target)
        return reply.result
    }

    private func finishWatchTest(_ id: UUID, response: [String: Any]?) {
        guard let pending = pendingWatchTest, pending.id == id else { return }
        pendingWatchTest = nil
        pending.timeout.cancel()
        pending.continuation.resume(returning: response)
        // Other tests can delay a pending disarm. The probe handles its own completion.
        if case .setBLEProbe = pending.action { return }
        Task { await sendPendingWatchBLEProbeStop() }
    }

    func setWatchBLEProbe(_ enabled: Bool, target: Controls.Target, device: SelectedSensor) {
        refreshWatchBLEProbe()
        guard watchTestTarget(for: device) == target else { return }
        if !enabled {
            guard watchBLEProbe?.target == target, watchBLEProbe?.status.isOn == true,
                  saveWatchBLEProbe(nil, for: target) else { return }
            watchBLEProbe = nil
            phoneBLEProbe.stop()
            Task { await sendPendingWatchBLEProbeStop() }
            return
        }
        guard watchBLEProbe?.status.isOn != true, session.isReachable, pendingWatchTest == nil else { return }
        // If setup is interrupted before its reply, disarm any probe the Watch may have started.
        guard saveWatchBLEProbe(nil, for: target) else { return }
        let serviceID = UUID()
        watchBLEProbe = (target, serviceID, .arming)
        phoneBLEProbe.start(serviceID: serviceID)
        Task { [weak self] in
            guard let self, self.watchBLEProbe?.serviceID == serviceID else { return }
            let result = await self.runWatchTest(.setBLEProbe(serviceID), target: target, device: device)
            self.refreshWatchBLEProbe()
            if self.watchBLEProbe?.serviceID == serviceID {
                if result == .bleProbeUpdated, self.saveWatchBLEProbe(serviceID, for: target) {
                    self.watchBLEProbe?.status = .waiting
                } else {
                    self.phoneBLEProbe.stop()
                    self.watchBLEProbe?.status = result == .openWatch ? .openWatch : .unavailable
                }
                NotificationCenter.default.post(name: DirectWatchSettings.statusChanged, object: nil)
            }
            await self.sendPendingWatchBLEProbeStop()
        }
    }

    func refreshWatchBLEProbe(retryPendingStop: Bool = false) {
        let directory = session.activationState == .activated ? session.watchDirectoryURL : nil
        let saved = directory.map(savedWatchBLEProbes(for:)) ?? []
        guard watchBLEProbe != nil || !saved.isEmpty else { return }
        let target = watchTestTarget()
        if lastWatchBLEProbeStopAttempt?.target != target { lastWatchBLEProbeStopAttempt = nil }
        if let probe = watchBLEProbe, probe.target != target {
            if probe.status.isOn { phoneBLEProbe.stop() }
            watchBLEProbe = nil
        }
        guard let target, target.watchDirectory == directory,
              let selection = saved.first(where: { $0.scope == target.scope }) else { return }
        if case .arming? = watchBLEProbe?.status { return }
        if let serviceID = selection.serviceID {
            guard watchBLEProbe == nil else { return }
            watchBLEProbe = (target, serviceID, .waiting)
            phoneBLEProbe.start(serviceID: serviceID)
        } else if session.isReachable, pendingWatchTest == nil,
                  retryPendingStop || lastWatchBLEProbeStopAttempt?.generation != selection.generation {
            Task { await sendPendingWatchBLEProbeStop(retry: retryPendingStop) }
        }
    }

    private func sendPendingWatchBLEProbeStop(retry: Bool = true) async {
        if case .arming? = watchBLEProbe?.status { return }
        guard session.activationState == .activated, session.isReachable, pendingWatchTest == nil,
              let directory = session.watchDirectoryURL else { return }
        let pendingStops = savedWatchBLEProbes(for: directory).filter { $0.serviceID == nil }
        guard !pendingStops.isEmpty, let target = watchTestTarget(), target.watchDirectory == directory,
              let stop = pendingStops.first(where: { $0.scope == target.scope }) else { return }
        if !retry, lastWatchBLEProbeStopAttempt?.target == target,
           lastWatchBLEProbeStopAttempt?.generation == stop.generation { return }
        // Status updates triggered by a reply must not send the same disarm again.
        lastWatchBLEProbeStopAttempt = (target, stop.generation, ProcessInfo.processInfo.systemUptime)
        defer { refreshWatchBLEProbe() }
        guard await runWatchTest(.setBLEProbe(nil), target: target) == .bleProbeUpdated else { return }
        let saved = savedWatchBLEProbes(for: directory)
        guard saved.contains(stop) else { return }
        storeWatchBLEProbes(saved.filter { $0 != stop }, for: directory)
    }

    private func watchBLEProbeKey(for directory: URL) -> String {
        "directWatch.testBLEProbe.\(directory.absoluteString)"
    }

    private func savedWatchBLEProbes(for directory: URL) -> [SavedWatchBLEProbe] {
        UserDefaults.standard.data(forKey: watchBLEProbeKey(for: directory))
            .flatMap { try? JSONDecoder().decode([SavedWatchBLEProbe].self, from: $0) } ?? []
    }

    private func saveWatchBLEProbe(_ serviceID: UUID?, for target: Controls.Target) -> Bool {
        // A superseded On may still be saved by the Watch if the new choice never reaches it.
        var saved = savedWatchBLEProbes(for: target.watchDirectory).filter { $0.scope != target.scope }.map { selection in
            guard selection.serviceID != nil else { return selection }
            return SavedWatchBLEProbe(scope: selection.scope, generation: UUID(), serviceID: nil)
        }
        saved.append(.init(scope: target.scope, generation: UUID(), serviceID: serviceID))
        return storeWatchBLEProbes(saved, for: target.watchDirectory)
    }

    @discardableResult
    private func storeWatchBLEProbes(_ saved: [SavedWatchBLEProbe], for directory: URL) -> Bool {
        let key = watchBLEProbeKey(for: directory)
        if saved.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
            return true
        }
        guard let data = try? JSONEncoder().encode(saved) else { return false }
        UserDefaults.standard.set(data, forKey: key)
        return true
    }

    @discardableResult
    private func recordWatchTestReport(_ report: DirectWatchTestLocation.Report, for target: Controls.Target) -> Bool {
        guard report.scope == target.scope, report.isFresh(),
              singleLink.isCurrentFence((target.selection, target.recovery)) else { return false }
        let previous = latestWatchTestReport.flatMap { $0.target == target ? $0.report : nil }
        guard previous.map({ $0.observedAt < report.observedAt }) ?? true else { return false }
        latestWatchTestReport = (target, report)
        if previous?.status != report.status || previous?.lastUpdateReceivedAt != report.lastUpdateReceivedAt {
            NotificationCenter.default.post(name: DirectWatchSettings.statusChanged, object: nil)
        }
        return true
    }
}
