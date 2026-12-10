import CoreLocation
import WatchKit

@MainActor protocol DirectWatchDiscoveryConnectTimeoutConfigurable: AnyObject {
    func setDiscoveryConnectTimeout(_ timeout: DirectWatchTestRequest.DiscoveryConnectTimeout)
}

/// Owns the optional Watch experiments while either collection policy is eligible.
@MainActor final class DirectWatchTestingRuntime: NSObject, @preconcurrency CLLocationManagerDelegate {
    private static let locationKey = "directWatch.testLocation"
    private static let bleProbeKey = "directWatch.testBLEProbe"
    private static let discoveryTimeoutKey = "directWatch.testDiscoveryConnectTimeout"

    private struct LocationSelection: Codable {
        let scope: DirectWatchTestRequest.Scope
        let settings: DirectWatchTestLocation
        // Optional so an existing preference with only scope and settings still restores.
        let recentCommands: [DirectWatchTestRequest]?
    }

    private var collectionScope: DirectWatchTestRequest.Scope?
    // Keep the latest accepted wire order across scope changes so a delayed retry cannot run again.
    private var latestRequest: (sentAt: Date, id: UUID)?
    private var locationManager: CLLocationManager?
    private var isUpdatingLocation = false
    private var requestedAuthorization = false
    private var locationPhase = DirectWatchTestLocation.Status.Phase.off
    private var locationSelection = UserDefaults.standard.data(forKey: DirectWatchTestingRuntime.locationKey)
        .flatMap { try? JSONDecoder().decode(LocationSelection.self, from: $0) }
    private var lastReportedLocationStatus: DirectWatchTestLocation.Status?
    private var lastUpdateReceivedAt: Date?
    var locationStatusChanged: (() -> Void)?
    private let bleProbe: DirectWatchBLEProbe.Watch
    private var bleProbeSelections = UserDefaults.standard.data(forKey: DirectWatchTestingRuntime.bleProbeKey)
        .flatMap { try? JSONDecoder().decode([DirectWatchTestRequest].self, from: $0) } ?? []
    private var discoveryTimeoutSelection = UserDefaults.standard.data(forKey: DirectWatchTestingRuntime.discoveryTimeoutKey)
        .flatMap { try? JSONDecoder().decode(DirectWatchTestRequest.self, from: $0) }

    init(logBLEProbe: @escaping (String) -> Void) {
        bleProbe = .init(log: logBLEProbe)
        super.init()
    }

    private var locationStatus: DirectWatchTestLocation.Status {
        .init(settings: locationSettings, phase: locationPhase,
              approximate: locationManager?.accuracyAuthorization == .reducedAccuracy)
    }

    private var locationSettings: DirectWatchTestLocation {
        guard let locationSelection, locationSelection.scope == collectionScope else { return .init() }
        return locationSelection.settings
    }

    func updateCollectionScope(_ scope: DirectWatchTestRequest.Scope?) {
        if collectionScope != scope {
            collectionScope = scope
            stopLocation(phase: .off, discardManager: true)
            lastReportedLocationStatus = nil
            bleProbe.stop()
        }
        refreshLocation()
        if let scope, let selection = bleProbeSelections.first(where: { $0.scope == scope }),
           case .setBLEProbe(.some(let serviceID)) = selection.action {
            _ = bleProbe.start(serviceID: serviceID)
        }
    }

    func locationReport(for scope: DirectWatchTestRequest.Scope) -> DirectWatchTestLocation.Report {
        .init(scope: scope, status: locationStatus, observedAt: .now, lastUpdateReceivedAt: lastUpdateReceivedAt)
    }

    func run(
        _ request: DirectWatchTestRequest, timeoutControl: (any DirectWatchDiscoveryConnectTimeoutConfigurable)?,
        isCurrent: () -> Bool
    ) -> [String: Any] {
        func isRequestCurrent() -> Bool {
            collectionScope == request.scope && request.isFresh() && isCurrent()
        }
        guard isRequestCurrent() else { return [:] }
        if let latestRequest, request.id == latestRequest.id || request.sentAt <= latestRequest.sentAt { return [:] }
        if case .setLocation = request.action,
           let previous = locationSelection?.recentCommands?.first(where: { $0.scope == request.scope }),
           previous.isFresh(), request.sentAt <= previous.sentAt { return [:] }
        // Keep a saved disarm authoritative over older live BLE commands after relaunch.
        if case .setBLEProbe = request.action,
           let selection = bleProbeSelections.first(where: { $0.scope == request.scope }),
           selection.isFresh(), request.sentAt <= selection.sentAt { return [:] }
        latestRequest = (request.sentAt, request.id)
        let result: DirectWatchTestRequest.Reply.Result
        switch request.action {
        case .setLocation(let settings): result = setLocation(settings, request: request)
        case .setBLEProbe(let serviceID): result = setBLEProbe(serviceID, request: request)
        case .readDiscoveryConnectTimeout, .setDiscoveryConnectTimeout:
            if timeoutControl != nil, case .singleLink = request.scope {
                if case .setDiscoveryConnectTimeout = request.action { result = saveDiscoveryConnectTimeout(request) }
                else { result = .discoveryConnectTimeout }
            } else { result = .unavailable }
        }
        guard isRequestCurrent() else { return [:] }
        var discoveryTimeout: DirectWatchTestRequest.DiscoveryConnectTimeout?
        if result == .discoveryConnectTimeout, case .singleLink(let grant) = request.scope {
            let timeout = discoveryConnectTimeout(for: grant)
            discoveryTimeout = timeout
            if case .setDiscoveryConnectTimeout = request.action { timeoutControl?.setDiscoveryConnectTimeout(timeout) }
        }
        return request.reply(result: result, report: locationReport(for: request.scope), discoveryConnectTimeout: discoveryTimeout)
    }

    func discoveryConnectTimeout(for grant: DirectWatchPolicyControls.Grant.ID) -> DirectWatchTestRequest.DiscoveryConnectTimeout {
        guard let selection = discoveryTimeoutSelection, selection.scope == .singleLink(grant),
              case .setDiscoveryConnectTimeout(let timeout) = selection.action else { return .standard }
        return timeout
    }

    private func saveDiscoveryConnectTimeout(_ request: DirectWatchTestRequest) -> DirectWatchTestRequest.Reply.Result {
        if let selection = discoveryTimeoutSelection, selection.scope == request.scope,
           selection.isFresh(), request.sentAt <= selection.sentAt { return .unavailable }
        guard let data = try? JSONEncoder().encode(request) else { return .unavailable }
        UserDefaults.standard.set(data, forKey: Self.discoveryTimeoutKey)
        discoveryTimeoutSelection = request
        return .discoveryConnectTimeout
    }

    func foregroundBLEProbe() { bleProbe.setForeground(true) }
    func backgroundBLEProbe() { bleProbe.setForeground(false) }

    func sendBLEProbe(for currentScope: DirectWatchTestRequest.Scope?) {
        guard let currentScope, currentScope == collectionScope else { return }
        bleProbe.sendProbe()
    }

    private func setBLEProbe(_ serviceID: UUID?, request: DirectWatchTestRequest) -> DirectWatchTestRequest.Reply.Result {
        // An older scope's disarm must leave the current On choice available to its own scope.
        let selections = bleProbeSelections.filter { selection in
            guard selection.scope != request.scope else { return false }
            if case .setBLEProbe(.some) = selection.action { return serviceID == nil }
            return selection.isFresh()
        } + [request]
        guard let data = try? JSONEncoder().encode(selections) else { return .unavailable }
        if let serviceID, !bleProbe.start(serviceID: serviceID) { return .openWatch }
        UserDefaults.standard.set(data, forKey: Self.bleProbeKey)
        bleProbeSelections = selections
        if serviceID == nil { bleProbe.stop() }
        return .bleProbeUpdated
    }

    private func setLocation(
        _ settings: DirectWatchTestLocation, request: DirectWatchTestRequest
    ) -> DirectWatchTestRequest.Reply.Result {
        let recentCommands = (locationSelection?.recentCommands ?? []).filter {
            $0.scope != request.scope && $0.isFresh()
        } + [request]
        let selection = LocationSelection(scope: request.scope, settings: settings, recentCommands: recentCommands)
        guard let data = try? JSONEncoder().encode(selection) else { return .unavailable }
        UserDefaults.standard.set(data, forKey: Self.locationKey)
        locationSelection = selection
        refreshLocation()
        return .locationUpdated
    }

    private func refreshLocation() {
        defer { reportLocationChange() }
        guard locationSettings.enabled else {
            stopLocation(phase: .off, discardManager: true)
            return
        }
        let isForeground = WKApplication.shared().applicationState == .active
        guard isUpdatingLocation || isForeground else {
            locationPhase = .openWatch
            return
        }
        if locationManager == nil {
            let manager = CLLocationManager()
            manager.distanceFilter = kCLDistanceFilterNone
            manager.allowsBackgroundLocationUpdates = true
            locationManager = manager
            manager.delegate = self
        }
        guard let manager = locationManager else { return }
        let accuracy = Double(locationSettings.accuracy.rawValue)
        if manager.desiredAccuracy != accuracy { manager.desiredAccuracy = accuracy }

        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            guard !isUpdatingLocation else { return }
            locationPhase = .starting
            isUpdatingLocation = true
            manager.startUpdatingLocation()
        case .notDetermined:
            stopLocation(phase: .permissionRequired)
            if isForeground && !requestedAuthorization {
                requestedAuthorization = true
                manager.requestWhenInUseAuthorization()
            }
        case .restricted, .denied:
            stopLocation(phase: .permissionDenied)
        @unknown default:
            stopLocation(phase: .unavailable)
        }
    }

    private func stopLocation(phase: DirectWatchTestLocation.Status.Phase, discardManager: Bool = false) {
        let manager = locationManager
        if discardManager {
            manager?.delegate = nil
            locationManager = nil
            requestedAuthorization = false
        }
        let wasUpdatingLocation = isUpdatingLocation
        isUpdatingLocation = false
        lastUpdateReceivedAt = nil
        locationPhase = phase
        if wasUpdatingLocation { manager?.stopUpdatingLocation() }
    }

    private func reportLocationChange() {
        let status = locationStatus
        guard status != lastReportedLocationStatus else { return }
        lastReportedLocationStatus = status
        locationStatusChanged?()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard manager === locationManager else { return }
        if manager.authorizationStatus != .notDetermined { requestedAuthorization = false }
        refreshLocation()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard manager === locationManager, isUpdatingLocation, !locations.isEmpty else { return }
        lastUpdateReceivedAt = .now
        locationPhase = .receiving
        reportLocationChange()
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError _: Error) {
        guard manager === locationManager, isUpdatingLocation else { return }
        locationPhase = .unavailable
        reportLocationChange()
    }
}
