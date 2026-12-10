//
//  DirectWatchDetailSetup.swift
//  xdripswift
//
//  Created by Reinier Nederstigt on 5/12/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

// Resolves the Direct to Watch navigation row and reading status for the selected sensor.

import Foundation

/// Direct to Watch controls and reading status for the selected peripheral detail screen.
struct DirectWatchDetailSetup {
    enum Link {
        case dualLink(context: DirectWatchSetupContext, diagnostics: DirectWatchDualLinkSetupView.Diagnostics)
        case singleLink(
            readStatus: @MainActor () -> DirectWatchSingleLinkSetupView.Status,
            updateStandby: @MainActor (DirectWatchSingleLinkPolicy.StandbyAction) async throws -> Void,
            handoff: (@MainActor (DirectWatchPolicyControls.Direction) async throws -> Void)?,
            liveControls: DirectWatchSingleLinkSetupView.LiveControls
        )
    }

    struct ReadingStatus {
        let isEnabled: @MainActor () -> Bool
        let at: @MainActor (Date) -> DirectWatchReadingStatus
    }

    let sectionID: String
    let link: Link?
    let readingStatus: ReadingStatus?
    private(set) var testing: DirectWatchTestingPhone.Controls?

    static func resolve(
        for peripheral: BluetoothPeripheral?, manager: BluetoothPeripheralManaging?,
        deviceName: @autoclosure () -> String, watchManager: WatchManager?
    ) -> Self? {
        guard let peripheral else { return nil }
        var detail = DirectWatchDexcomSetup.detail(for: peripheral, manager: manager, deviceName: deviceName())
            ?? DirectWatchLibreSetup.detail(for: peripheral, manager: manager, watchManager: watchManager)
        if let watchManager, let link = detail?.link {
            switch link {
            case .dualLink(let context, _):
                detail?.testing = watchManager.watchTesting(for: .dualLink {
                    guard let saved = context.readSavedSetup(), context.savedOption(saved) != nil else { return nil }
                    return saved.binding
                })
            case .singleLink:
                if let sensor = peripheral as? DirectWatchSingleLinkSelection.Peripheral {
                    detail?.testing = watchManager.watchTesting(for: .singleLink(
                        sensor.objectID, supportsDiscoveryConnectTimeout: sensor is Libre2
                    ))
                }
            }
        }
        return detail
    }

    @MainActor static func listReadingStatus(
        for peripheral: BluetoothPeripheral, at date: Date, watchManager: WatchManager?
    ) -> DirectWatchReadingStatus? {
        if let status = DirectWatchLibreSetup.readingStatus(for: peripheral, at: date, watchManager: watchManager) {
            return status == .off ? nil : status
        }
        return DirectWatchDexcomSetup.readingStatus(for: peripheral, at: date)
    }
}
