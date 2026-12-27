import CloudKit
import UIKit
import XCTest
@testable import Sui_Manga

/// What no simulator can show: Apple's Japanese speech model and a real iCloud account. Run these
/// on a device, signed in to iCloud, with TEST_RUNNER_HOSHI_DEVICE_ACCEPTANCE=1 for xcodebuild. The
/// backup goes to the container's development environment and is removed again.
nonisolated final class DeviceAcceptanceTests: XCTestCase {
    /// A folder of its own for each test, or a skip when no device run was asked for.
    private func folder() throws -> URL {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["HOSHI_DEVICE_ACCEPTANCE"] == "1", "Runs on a device, on request.")
        guard HoshiAutomation.isDeviceAcceptance else {
            throw XCTSkip("Device acceptance requires a Debug test host.")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    @MainActor private func wait(_ what: String, seconds: Double, until done: () -> Bool) async throws {
        let end = ProcessInfo.processInfo.systemUptime + seconds
        while !done(), ProcessInfo.processInfo.systemUptime < end { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(done(), "\(what) took longer than \(Int(seconds)) seconds")
    }

    #if targetEnvironment(simulator)
    @MainActor func testAcceptanceHostKeepsTheScreenAwakeBetweenTasks() async throws {
        try XCTSkipUnless(HoshiAutomation.isDeviceAcceptance)
        try await wait("Starting the test host", seconds: 5) { UIApplication.shared.isIdleTimerDisabled }
        ScreenAwake.set(.transcription, true)
        ScreenAwake.set(.transcription, false)
        XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)
    }
    #endif

    @MainActor func testTheSampleRecordingIsTranscribedOnThisDevice() async throws {
        let root = try folder()
        let sample = try XCTUnwrap(BundledMedia.samples.audio, "Build with the welcome samples.")
        let library = LocalPodcastLibrary(root: root)
        let recording = try await library.importAudio(from: sample)
        let transcriptions = LocalPodcastTranscriptions(library: library)
        let started = ProcessInfo.processInfo.systemUptime
        transcriptions.start(recording.id)
        try await wait("The transcription", seconds: 240) { transcriptions.isIdle }
        XCTAssertNil(transcriptions.states[recording.id], "\(String(describing: transcriptions.states[recording.id]))")
        let transcript = try XCTUnwrap(library.transcript(recording.id))
        print("DEVICE transcript: \(transcript.lines.count) lines of \(Int(recording.durationSeconds)) s in \(Int(ProcessInfo.processInfo.systemUptime - started)) s")
        for line in transcript.lines { print(String(format: "DEVICE %6.2f–%6.2f ", line.start, line.end) + line.text) }
        XCTAssertGreaterThan(transcript.lines.count, 1)
        XCTAssertTrue(transcript.lines.map(\.text).joined().contains("日本語"))
        XCTAssertEqual(transcript.lines.map(\.start), transcript.lines.map(\.start).sorted())
        XCTAssertLessThanOrEqual(try XCTUnwrap(transcript.lines.last).end, recording.durationSeconds + 1)
    }

    @MainActor func testARecordingGoesToICloudAndComesBack() async throws {
        let root = try folder()
        let sample = try XCTUnwrap(BundledMedia.samples.audio, "Build with the welcome samples.")
        let store = ICloudRecordingBackup()
        let phone = LocalPodcastLibrary(root: root.appendingPathComponent("phone"))
        let tablet = LocalPodcastLibrary(root: root.appendingPathComponent("tablet"))
        let sending = LocalPodcastBackups(library: phone) { (store, .iCloud, "icloud") }
        let receiving = LocalPodcastBackups(library: tablet) { (store, .iCloud, "icloud") }
        let recording = try await phone.importAudio(from: sample, title: "Seiun device test")
        try phone.saveTranscript(PodcastTranscript(episode: recording.id, duration: recording.durationSeconds,
                                                   lines: [.init(start: 0, end: 2, text: "朝の散歩", english: nil)]), id: recording.id)
        do {
            await sending.refresh()
            XCTAssertNil(sending.listError)
            XCTAssertEqual(sending.status(recording.id), .notBackedUp)
            sending.upload(recording.id)
            try await wait("The upload", seconds: 90) { sending.isIdle }
            XCTAssertNil(sending.errors[recording.id])
            XCTAssertEqual(sending.status(recording.id), .backedUp)

            await receiving.refresh()
            XCTAssertTrue(receiving.remoteOnly.contains { $0.id == recording.id }, "The other device does not list the backup.")
            receiving.download(recording.id)
            try await wait("The download", seconds: 90) { receiving.isIdle }
            XCTAssertNil(receiving.errors[recording.id])
            XCTAssertEqual(tablet.episodes.first?.title, "Seiun device test")
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(tablet.audioURL(recording.id))), try Data(contentsOf: sample))
            XCTAssertEqual(tablet.transcript(recording.id)?.lines.map(\.text), ["朝の散歩"])
        } catch {
            try? await store.delete(recording.id)
            throw error
        }
        sending.removeBackup(recording.id)
        try await wait("Removing the backup", seconds: 60) { sending.isIdle }
        XCTAssertNil(sending.errors[recording.id])
        let left = try await store.list()
        XCTAssertFalse(left.contains { $0.id == recording.id }, "The backup is still there.")
    }
}
