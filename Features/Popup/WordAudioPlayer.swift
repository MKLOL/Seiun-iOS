//
//  WordAudioPlayer.swift
//  Hoshi Reader
//
//  Copyright © 2026 HuangAntimony.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation
import AVFoundation
import os

/// AVPlayers in the same app share an audio session; taking Now Playing ownership alone
/// does not pause the previous player. Keep one long-form source audible at a time, and
/// serialize all AVAudioSession IPC off the main thread on one queue to prevent UI hangs
/// and activation/deactivation races.
@MainActor final class LongFormAudioCoordinator {
    static let shared = LongFormAudioCoordinator()
    private var owner: UUID?
    private var pauseCurrent: (() -> Void)?
    private nonisolated struct AudioState {
        var active = false
        var generation: UInt64 = 0
        /// A word can be played while a long-form player starts. It must not replace that request,
        /// which would never be answered and leave the player waiting.
        var longFormGeneration: UInt64 = 0
        mutating func next(forLongForm: Bool) -> UInt64 {
            generation &+= 1
            if forLongForm { longFormGeneration &+= 1 }
            return forLongForm ? longFormGeneration : generation
        }
        func isCurrent(_ request: UInt64, forLongForm: Bool) -> Bool {
            forLongForm ? (active && longFormGeneration == request) : generation == request
        }
    }
    private nonisolated static let audioState = OSAllocatedUnfairLock(initialState: AudioState())
    private nonisolated static let sessionQueue = DispatchQueue(label: "com.ristache.seiun.audio-session", qos: .userInitiated)
    var isActive: Bool { owner != nil }
    nonisolated static var isAudioActive: Bool { audioState.withLock { $0.active } }

    /// Activates the shared audio session off the main thread on the same serial queue used for
    /// deactivation. When `forLongForm` is false (word pronunciation), an active long-form
    /// player's category is preserved so Now Playing controls stay intact.
    nonisolated static func activateAudio(
        category: AVAudioSession.Category,
        mode: AVAudioSession.Mode,
        options: AVAudioSession.CategoryOptions = [],
        forLongForm: Bool = true
    ) async throws {
        let generation = audioState.withLock { $0.next(forLongForm: forLongForm) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            sessionQueue.async {
                let isCurrent = audioState.withLock { $0.isCurrent(generation, forLongForm: forLongForm) }
                guard isCurrent else {
                    continuation.resume()
                    return
                }
                do {
                    if forLongForm || !isAudioActive {
                        let session = AVAudioSession.sharedInstance()
                        try session.setCategory(category, mode: mode, options: options)
                        try session.setActive(true, options: [])
                    }
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    nonisolated static func activateAudio(
        category: AVAudioSession.Category,
        mode: AVAudioSession.Mode,
        options: AVAudioSession.CategoryOptions = [],
        forLongForm: Bool = true,
        completion: (@MainActor @Sendable (Error?) -> Void)? = nil
    ) {
        let generation = audioState.withLock { $0.next(forLongForm: forLongForm) }
        sessionQueue.async {
            let isCurrent = audioState.withLock { $0.isCurrent(generation, forLongForm: forLongForm) }
            guard isCurrent else { return }
            do {
                if forLongForm || !isAudioActive {
                    let session = AVAudioSession.sharedInstance()
                    try session.setCategory(category, mode: mode, options: options)
                    try session.setActive(true, options: [])
                }
                if let completion {
                    Task { @MainActor in completion(nil) }
                }
            } catch {
                if let completion {
                    Task { @MainActor in completion(error) }
                }
            }
        }
    }

    nonisolated static func deactivateAudioIfInactive() {
        let generation: UInt64? = audioState.withLock { state in
            state.active ? nil : state.generation
        }
        guard let generation else { return }
        // Run AVAudioSession IPC off the main thread and outside the lock so it never stalls UI or causes priority inversion.
        sessionQueue.async {
            let stillInactive = audioState.withLock { state in
                !state.active && state.generation == generation
            }
            guard stillInactive else { return }
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        }
    }

    func begin(owner: UUID, pause: @escaping () -> Void) {
        let previous = self.owner == owner ? nil : pauseCurrent
        self.owner = owner; pauseCurrent = pause
        Self.audioState.withLock {
            $0.active = true
            _ = $0.next(forLongForm: true)
        }
        previous?()
    }
    func end(owner: UUID) {
        guard self.owner == owner else { return }
        self.owner = nil; pauseCurrent = nil
        Self.audioState.withLock {
            $0.active = false
            _ = $0.next(forLongForm: true)
        }
    }
}

actor WordAudioPlayer {
    static let shared = WordAudioPlayer()
    
    private var player: AVPlayer?
    private var playToEndObserver: NSObjectProtocol?
    private var failedToEndObserver: NSObjectProtocol?
    private var id: UUID?
    private var playToken: UInt64 = 0
    /// Counts requests for silence, so that a recording still being fetched can tell it is unwanted.
    private(set) var silences: UInt64 = 0
    private var temporaryAudio: URL?
    
    private init() {}
    
    func stop(id: UUID? = nil) {
        if let id, id != self.id {
            return
        }
        cleanupPlayback(token: playToken)
        if id == nil {
            silences &+= 1
            playToken &+= 1 // also one that is about to start
        }
    }
    
    /// `silences` is their number when the recording was asked for. It stays quiet after another.
    func playRecording(_ data: Data, extension ext: String, requestedMode: AudioPlaybackMode, id: UUID,
                       silences: UInt64? = nil) async -> Bool {
        guard silences == nil || silences == self.silences else { return false }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("seiun-preview-\(UUID()).\(ext)")
        guard !Task.isCancelled, (try? data.write(to: url)) != nil else { return false }
        guard await play(urlString: url.absoluteString, requestedMode: requestedMode, id: id, temporary: true) else {
            try? FileManager.default.removeItem(at: url)
            return false
        }
        return true
    }

    @discardableResult
    func play(urlString: String, requestedMode: AudioPlaybackMode, id: UUID, temporary: Bool = false) async -> Bool {
        guard let url = URL(string: urlString) else {
            return false
        }
        
        stopPlayer()
        playToken &+= 1
        let token = playToken
        
        do {
            try await LongFormAudioCoordinator.activateAudio(
                category: .playback,
                mode: .spokenAudio,
                options: categoryOptions(for: requestedMode),
                forLongForm: false
            )
        } catch {
            return false
        }
        guard playToken == token else { return false }
        guard !Task.isCancelled else {
            LongFormAudioCoordinator.deactivateAudioIfInactive()
            return false
        }
        if temporary { temporaryAudio = url }
        
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        player.isMuted = VideoDefaults.isTestRun // simulators play through the Mac's speakers
        self.player = player
        self.id = id
        
        playToEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task {
                await self.cleanupPlayback(token: token)
            }
        }
        
        failedToEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task {
                await self.cleanupPlayback(token: token)
            }
        }
        
        player.play()
        return true
    }
    
    private func cleanupPlayback(token: UInt64) {
        guard playToken == token else { return }
        stopPlayer()
        LongFormAudioCoordinator.deactivateAudioIfInactive()
    }
    
    private func stopPlayer() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        if let temporaryAudio {
            try? FileManager.default.removeItem(at: temporaryAudio)
            self.temporaryAudio = nil
        }
        id = nil
        
        if let playToEndObserver {
            NotificationCenter.default.removeObserver(playToEndObserver)
            self.playToEndObserver = nil
        }
        if let failedToEndObserver {
            NotificationCenter.default.removeObserver(failedToEndObserver)
            self.failedToEndObserver = nil
        }
    }
    
    private func categoryOptions(for mode: AudioPlaybackMode) -> AVAudioSession.CategoryOptions {
        switch mode {
        case .interrupt:
            return []
        case .duck:
            return [.mixWithOthers, .duckOthers]
        case .mix:
            return [.mixWithOthers]
        }
    }
}
