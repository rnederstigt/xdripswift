import SwiftUI

/// The experiments appear in the same Testing and Logs form for both link policies.
struct DirectWatchTestingSections: View {
    let testing: DirectWatchTestingPhone.Controls
    let now: Date

    @State private var testingSnapshot: DirectWatchTestingPhone.Controls.Snapshot?
    @State private var pendingCommand: DirectWatchTestRequest.Action?
    @State private var locationUnconfirmed = false
    @State private var discoveryConnectTimeoutReadAttempt: DirectWatchTestingPhone.Controls.Target?

    var body: some View {
        Group {
            watchLocationSection(testingSnapshot)
            watchBLEProbeSection(testingSnapshot)
            if testing.supportsDiscoveryConnectTimeout {
                discoveryConnectTimeoutSection
            }
        }
        .onAppear(perform: reload)
        .onChange(of: now) { _ in reload() }
    }

    private var controlsDisabled: Bool {
        pendingCommand != nil || testingSnapshot?.canSend != true
    }

    private var discoveryConnectTimeoutReadTarget: DirectWatchTestingPhone.Controls.Target? {
        guard let snapshot = testingSnapshot, snapshot.canSend, snapshot.discoveryConnectTimeout == nil else { return nil }
        return snapshot.target
    }

    private var discoveryConnectTimeoutSection: some View {
        Section {
            if let snapshot = testingSnapshot {
                if let timeout = snapshot.discoveryConnectTimeout {
                    Picker(DirectWatchTestingText.discoveryConnectTimeout, selection: Binding(get: { timeout }, set: { value in
                        guard value != timeout else { return }
                        update(.setDiscoveryConnectTimeout(value), target: snapshot.target)
                    })) {
                        ForEach(DirectWatchTestRequest.DiscoveryConnectTimeout.allCases, id: \.self) {
                            Text(DirectWatchTestingText.discoveryConnectTimeoutSeconds($0.rawValue)).tag($0)
                        }
                    }
                    .pickerStyle(.segmented)
                } else {
                    Button(testingText("directWatchCheckDiscoveryConnectTimeout", "Check Watch timeout")) {
                        update(.readDiscoveryConnectTimeout, target: snapshot.target)
                    }
                }
            } else {
                Text(DirectWatchTestingText.watchTestWaitingForCollection)
            }
        } header: {
            Text(DirectWatchTestingText.discoveryConnectTimeout)
        } footer: {
            Text(testingText("directWatchDiscoveryConnectTimeoutAdvice",
                             "Sets how long the Watch waits to connect after FDE3 discovery finds the sensor. The default is 5 seconds."))
        }
        .disabled(controlsDisabled)
        .task(id: discoveryConnectTimeoutReadTarget) {
            guard let target = discoveryConnectTimeoutReadTarget, discoveryConnectTimeoutReadAttempt != target else { return }
            _ = await update(.readDiscoveryConnectTimeout, target: target)?.value
        }
    }

    @ViewBuilder private func watchBLEProbeSection(_ snapshot: DirectWatchTestingPhone.Controls.Snapshot?) -> some View {
        let status = snapshot?.bleProbe ?? .off
        Section {
            Toggle(testingText("directWatchWatchBLEProbe", "Watch BLE Probe"), isOn: Binding(get: { status.isOn }, set: { enabled in
                guard let snapshot else { return }
                testing.setBLEProbe(enabled, snapshot.target)
                reload()
            }))
            .disabled(!status.isOn && controlsDisabled)
        } footer: {
            switch status {
            case .arming: Text("Setting up the probe on your Watch.")
            case .waiting: Text(testingText("directWatchWatchBLEProbeWaiting", "Waiting for a Bluetooth test signal."))
            case .received(let receipt): Text(DirectWatchTestingText.watchBLEProbeReceived(at: receipt))
            case .openWatch: Text(DirectWatchTestingText.watchTestOpenWatch)
            case .unavailable: Text("Couldn’t confirm probe setup on your Watch.")
            case .off:
                Text(snapshot == nil ? DirectWatchTestingText.watchTestWaitingForCollection : DirectWatchTestingText.watchBLEProbeAdvice)
            }
        }
    }

    @ViewBuilder private func watchLocationSection(_ snapshot: DirectWatchTestingPhone.Controls.Snapshot?) -> some View {
        let report = snapshot?.location
        let location = report?.status.settings ?? DirectWatchTestLocation()
        let isFresh = report?.isFresh(at: now) == true
        Section {
            Toggle(testingText("directWatchWatchLocation", "Watch Location"), isOn: Binding(get: { location.enabled }, set: {
                update(.setLocation(.init(enabled: $0, accuracy: location.accuracy)), target: snapshot?.target)
            }))
            if location.enabled {
                if isFresh && report?.status.approximate == true {
                    LabeledContent(DirectWatchTestingText.watchLocationAccuracy,
                                   value: testingText("directWatchApproximateLocation", "Approximate"))
                } else {
                    Picker(DirectWatchTestingText.watchLocationAccuracy, selection: Binding(get: { location.accuracy }, set: {
                        update(.setLocation(.init(enabled: true, accuracy: $0)), target: snapshot?.target)
                    })) {
                        ForEach(DirectWatchTestLocation.Accuracy.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                }
            }
        } header: {
            Text(testingText("directWatchBackgroundCollection", "Background collection and delivery"))
        } footer: {
            Text(locationFooter(isFresh ? report : nil))
            if snapshot == nil { Text(DirectWatchTestingText.watchTestWaitingForCollection) }
            if !isFresh, let report {
                Text(String(format: TextsDirectWatch.lastReportedFormat, report.observedAt.formatted(
                    date: Calendar.current.isDate(report.observedAt, inSameDayAs: now) ? .omitted : .numeric, time: .standard
                )))
            }
        }
        .disabled(controlsDisabled)
    }

    private func locationFooter(_ report: DirectWatchTestLocation.Report?) -> String {
        if case .setLocation? = pendingCommand { return testingText("directWatchWatchLocationUpdating", "Updating Watch location settings…") }
        if locationUnconfirmed { return DirectWatchTestingText.watchLocationUnconfirmed }
        switch report?.status.phase {
        case .waitingForCollection: return DirectWatchTestingText.watchTestWaitingForCollection
        case .openWatch: return DirectWatchTestingText.watchTestOpenWatch
        case .permissionRequired: return testingText("directWatchWatchLocationPermission", "Allow location access in xDrip on your Watch.")
        case .permissionDenied:
            return testingText("directWatchWatchLocationDenied", "Location access is off. Check xDrip’s location permission on your Watch.")
        case .starting: return testingText("directWatchWatchLocationStarting", "Waiting for a location update.")
        case .receiving: return DirectWatchTestingText.watchLocationReceived(at: report?.lastUpdateReceivedAt)
        case .unavailable: return testingText("directWatchWatchLocationUnavailable", "Watch location is currently unavailable.")
        case .off, nil:
            return testingText("directWatchWatchLocationAdvice",
                               "Uses location updates to help xDrip collect readings on the Watch in the background. This can increase battery use. xDrip discards location coordinates.")
        }
    }

    @MainActor @discardableResult
    private func update(
        _ action: DirectWatchTestRequest.Action, target: DirectWatchTestingPhone.Controls.Target?
    ) -> Task<Void, Never>? {
        guard let target, pendingCommand == nil else { return nil }
        switch action {
        case .readDiscoveryConnectTimeout: discoveryConnectTimeoutReadAttempt = target
        case .setDiscoveryConnectTimeout: discoveryConnectTimeoutReadAttempt = nil
        case .setLocation: break
        case .setBLEProbe: return nil
        }
        pendingCommand = action
        return Task {
            let result = await testing.run(action, target)
            pendingCommand = nil
            reload()
            if case .setLocation = action, testingSnapshot?.target == target {
                locationUnconfirmed = result != .locationUpdated
            }
        }
    }

    private func reload() {
        let snapshot = testing.snapshot()
        if snapshot?.target != testingSnapshot?.target {
            locationUnconfirmed = false
            discoveryConnectTimeoutReadAttempt = nil
        }
        testingSnapshot = snapshot
    }
}

private func testingText(_ key: String, _ fallback: String) -> String {
    NSLocalizedString(key, tableName: "Localizable", bundle: .main, value: fallback, comment: "Direct to Watch")
}

private enum DirectWatchTestingText {
    static var watchLocationAccuracy: String { testingText("directWatchWatchLocationAccuracy", "Location Accuracy") }
    static var watchLocationUnconfirmed: String { testingText("directWatchWatchLocationUnconfirmed", "Couldn’t confirm the location setting. Open xDrip on your Watch and try again.") }
    static var watchTestWaitingForCollection: String { testingText("directWatchWatchLocationWaiting", "Waiting for the Watch to collect.") }
    static var watchTestOpenWatch: String { testingText("directWatchWatchTestOpenWatch", "Open xDrip on your Watch and try again.") }
    static func watchLocationReceived(at receipt: Date?) -> String {
        guard let receipt else { return testingText("directWatchWatchLocationReceiving", "Location update received on the Watch.") }
        return String(format: testingText("directWatchWatchLocationReceivedFormat", "Last location update received on the Watch at %@."),
                      receipt.formatted(watchTestReceiptTime))
    }
    static var watchBLEProbeAdvice: String {
        testingText("directWatchWatchBLEProbeAdvice", "Uses Bluetooth test signals to help xDrip deliver readings to the iPhone in the background. This can increase battery use. The Watch sends one signal after each fresh reading it saves.")
    }
    static var discoveryConnectTimeout: String { testingText("directWatchDiscoveryConnectTimeout", "FDE3 connection timeout") }
    static func discoveryConnectTimeoutSeconds(_ seconds: Int) -> String {
        if seconds == 120 { return testingText("directWatchDiscoveryConnectTimeoutTwoMinutes", "2 minutes") }
        return String(format: testingText("directWatchDiscoveryConnectTimeoutSeconds", "%d seconds"), seconds)
    }
    static func watchBLEProbeReceived(at receipt: Date) -> String {
        String(format: testingText("directWatchWatchBLEProbeReceivedFormat", "Last probe received on the iPhone at %@."),
               receipt.formatted(watchTestReceiptTime))
    }
    private static let watchTestReceiptTime: Date.FormatStyle = .dateTime.hour().minute().second()
}
