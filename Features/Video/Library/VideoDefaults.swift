//
//  VideoDefaults.swift
//  Hoshi Reader
//
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation

/// The video player's preferences that apply to every video. What belongs to one video (position,
/// subtitle delay, crop) is saved with that video in the library.
nonisolated enum VideoDefaults {
    static let writerKey = "videoDeviceWriter"
    static let doubleTapSeekKey = "videoDoubleTapSeekSeconds"
    static let detectBarsKey = "videoDetectBarsAutomatically"
    private static let keepLastSubtitleKey = "videoKeepLastSubtitle"

    /// UI runs and hosted unit tests: nothing is heard and no picture is cropped by itself.
    static let isTestRun = ProcessInfo.processInfo.environment.keys.contains { $0.hasPrefix("HOSHI_UI_TESTING") }
        || NSClassFromString("XCTestCase") != nil

    /// Keep the last subtitle visible through gaps. On by default.
    static var keepLastSubtitle: Bool {
        get { UserDefaults.standard.object(forKey: keepLastSubtitleKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: keepLastSubtitleKey) }
    }
    /// Look for bars encoded into a video the first time it plays. On by default.
    static var detectBarsAutomatically: Bool {
        UserDefaults.standard.object(forKey: detectBarsKey) as? Bool ?? true
    }
}
