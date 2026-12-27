//
//  LocalFileServer.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  Copyright © 2022-2026 Ankiconnect Android.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation
import Network
import os
import SQLite3
import UIKit

@MainActor
class LocalFileServer {
    static let shared = LocalFileServer()
    
    // AnkiConnect needs 8765 on the same loopback interface when the iPad app runs on a Mac.
    nonisolated static let port: UInt16 = 18765
    nonisolated static let localAudioPath = "Audio/android.db"
    static let localAudioURL = "http://localhost:\(port)/localaudio/get/?term={term}&reading={reading}"
    
    private var listener: NWListener?
    private var listenerGeneration: UInt64 = 0
    private var retryCount = 0
    private nonisolated let backgroundTaskLock = OSAllocatedUnfairLock(initialState: UIBackgroundTaskIdentifier.invalid)
    private nonisolated static let sqliteQueue = DispatchQueue(label: "com.ristache.seiun.local-audio-db", qos: .userInitiated)
    private var coverData: Data?
    // AnkiMobile can request both recordings after the app switch. Keep separate
    // URLs across a few overlapping drafts and never substitute a newer recording.
    private var cardSounds: [(path: String, bytes: Data, type: String)] = []
    private var expiration: Task<Void, Never>?
    private var localAudioEnabled = false
    
    private var shouldServe: Bool {
        localAudioEnabled || coverData != nil || !cardSounds.isEmpty
    }
    
    private nonisolated static let defaultSources = ["nhk16", "daijisen", "shinmeikai8", "jpod", "jpod_alternate", "taas", "ozk5", "forvo", "forvo_ext", "forvo_ext2"]
    private static let emptyAudioResponse = Data(#"{"type":"audioSourceList","audioSources":[]}"#.utf8)
    private nonisolated static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    
    private init() {}
    
    private nonisolated static func katakanaToHiragana(_ text: String) -> String {
        let scalars = text.unicodeScalars.map { scalar -> UnicodeScalar in
            let value = scalar.value
            if value >= 0x30A1 && value <= 0x30F6 {
                return UnicodeScalar(value - 0x60)!
            }
            return scalar
        }
        return String(String.UnicodeScalarView(scalars))
    }
    
    private func scheduleRetry(for generation: UInt64) {
        guard retryCount < 5 else { return }
        retryCount += 1
        let delay = min(2.0, 0.3 * Double(retryCount))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.listenerGeneration == generation, self.listener == nil, self.shouldServe else { return }
            self.startServer()
        }
    }
    
    private func startServer() {
        guard listener == nil else {
            return
        }
        listenerGeneration &+= 1
        let generation = listenerGeneration
        
        let newListener: NWListener
        do {
            // Everything served here is fetched on this device, through localhost: by AnkiMobile
            // and by the app's own pages. Nothing on the network needs to reach it.
            let parameters = NWParameters.tcp
            parameters.requiredInterfaceType = .loopback
            newListener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: Self.port)!)
        } catch {
            // The port can still be held by the previous listener on a fast relaunch / audio-server
            // toggle / background→foreground churn. Retry with bounded backoff instead of trapping.
            listener = nil
            scheduleRetry(for: generation)
            return
        }
        newListener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, self.listenerGeneration == generation else {
                    return
                }
                switch state {
                case .ready:
                    self.retryCount = 0
                case .failed:
                    self.listener = nil
                    self.scheduleRetry(for: generation)
                default:
                    break
                }
            }
        }
        newListener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                self?.handleConnection(connection)
            }
        }
        newListener.start(queue: .main)
        listener = newListener
    }
    
    private func stopServer() {
        // only stop if no more files are served
        guard !shouldServe else {
            return
        }
        
        listenerGeneration &+= 1
        retryCount = 0
        listener?.cancel()
        listener = nil
    }
    
    func startBackgroundTask() {
        guard listener != nil else { return }
        let alreadyActive = backgroundTaskLock.withLock { $0 != .invalid }
        guard !alreadyActive else { return }
        let generation = listenerGeneration
        let lock = backgroundTaskLock
        let taskID = UIApplication.shared.beginBackgroundTask(withName: "LocalFileServer") { [weak self] in
            // End the background task synchronously inside the expiration handler per UIKit contract.
            let expiredID = lock.withLock { current -> UIBackgroundTaskIdentifier in
                let existing = current
                current = .invalid
                return existing
            }
            if expiredID != .invalid {
                UIApplication.shared.endBackgroundTask(expiredID)
            }
            Task { @MainActor in
                guard let self, self.listenerGeneration == generation else { return }
                self.listenerGeneration &+= 1
                self.listener?.cancel()
                self.listener = nil
            }
        }
        lock.withLock { $0 = taskID }
    }
    
    func endBackgroundTask() {
        let taskID = backgroundTaskLock.withLock { current -> UIBackgroundTaskIdentifier in
            let existing = current
            current = .invalid
            return existing
        }
        guard taskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(taskID)
    }
    
    func setAudioServer(enabled: Bool) {
        guard localAudioEnabled != enabled else {
            if enabled {
                retryCount = 0
                startServer()
            }
            return
        }
        localAudioEnabled = enabled
        if enabled {
            listenerGeneration &+= 1
            retryCount = 0
            listener?.cancel()
            listener = nil
            startServer()
        } else {
            stopServer()
        }
    }
    
    func setCover(file: URL) throws {
        coverData = try Data(contentsOf: file)
        retryCount = 0
        startServer()
    }
    
    func serveSound(_ data: Data, extension ext: String) -> String {
        let path = "/anki/\(UUID().uuidString).\(ext)"
        let types = ["m4a": "audio/mp4", "aac": "audio/aac", "wav": "audio/wav", "ogg": "audio/ogg",
                     "oga": "audio/ogg", "opus": "audio/opus", "flac": "audio/flac"]
        cardSounds.append((path, data, types[ext] ?? "audio/mpeg"))
        while cardSounds.count > 8 { cardSounds.removeFirst() }
        expiration?.cancel()
        expiration = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(120)) } catch { return }
            self?.cardSounds.removeAll()
            self?.stopServer()
        }
        retryCount = 0
        startServer()
        return "http://localhost:\(Self.port)\(path)"
    }

    func waitForSoundServer() async -> Bool {
        for _ in 0..<60 {
            if listener?.state == .ready { return true }
            do { try await Task.sleep(for: .milliseconds(25)) } catch { return false }
        }
        return false
    }
    
    func clearMedia() {
        coverData = nil
        // A callback from one draft must not discard audio for another.
        // The bounded sound cache expires independently.
        stopServer()
    }
    
    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: .main)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, error in
            if error != nil {
                connection.cancel()
                return
            }
            Task { @MainActor in
                guard let self, let data, !data.isEmpty else {
                    connection.cancel()
                    return
                }
                self.respond(to: connection, requestData: data)
            }
        }
    }
    
    private func respond(to connection: NWConnection, requestData: Data) {
        let request = parseRequest(from: requestData)
        let path = request.path
        
        if path.hasPrefix("/cover/cover.") {
            getCover(to: connection)
        } else if let sound = cardSounds.first(where: { $0.path == path }) {
            send(sound.bytes, status: "200 OK", contentType: sound.type, to: connection)
        } else if path == "/localaudio/get/" {
            getAudioSources(request, to: connection)
        } else if path.hasPrefix("/localaudio/") {
            getAudio(percentEncodedPath: request.percentEncodedPath, to: connection)
        } else {
            send(Data(), status: "404 Not Found", contentType: "text/plain; charset=utf-8", to: connection)
        }
    }
    
    private func sendEmpty(to connection: NWConnection) {
        send(Self.emptyAudioResponse, status: "200 OK", contentType: "application/json", to: connection)
    }
    
    // https://github.com/KamWithK/AnkiconnectAndroid/blob/d79d7543df63894cac726f255780369cd0e6b177/app/src/main/java/com/kamwithk/ankiconnectandroid/routing/LocalAudioAPIRouting.java#L102
    private func getAudioSources(_ request: Request, to connection: NWConnection) {
        let term = request.query["term"] ?? ""
        let rawReading = request.query["reading"] ?? ""
        let reading = Self.katakanaToHiragana(rawReading)
        guard let dbURL = try? BookStorage.getAppDirectory().appendingPathComponent(Self.localAudioPath) else {
            sendEmpty(to: connection)
            return
        }
        Self.sqliteQueue.async {
            let responseData = Self.queryAudioSources(dbURL: dbURL, term: term, reading: reading)
            Task { @MainActor in
                if let responseData {
                    self.send(responseData, status: "200 OK", contentType: "application/json", to: connection)
                } else {
                    self.sendEmpty(to: connection)
                }
            }
        }
    }

    private nonisolated static func queryAudioSources(dbURL: URL, term: String, reading: String) -> Data? {
        var db: OpaquePointer?
        let openStatus = sqlite3_open_v2(dbURL.path(percentEncoded: false), &db, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(db) }
        guard openStatus == SQLITE_OK, db != nil else { return nil }
        
        // Technically Ankiconnect Android and the original Local Audio plugin return multiple entries
        // sort by matching reading first for more accurate results
        let sortOrder = "CASE source " + defaultSources.indices.map { "WHEN ? THEN \($0) " }.joined() + "ELSE 999 END"
        let sql: String
        if reading.isEmpty {
            sql = """
                SELECT source, file FROM entries
                WHERE expression = ? AND file LIKE '%.mp3'
                ORDER BY \(sortOrder)
                LIMIT 1;
                """
        } else {
            sql = """
                SELECT source, file FROM entries
                WHERE (expression = ? OR reading = ?) AND file LIKE '%.mp3'
                ORDER BY CASE WHEN reading = ? THEN 0 ELSE 1 END, \(sortOrder)
                LIMIT 1;
                """
        }
        
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        
        sqlite3_bind_text(stmt, 1, term, -1, sqliteTransient)
        var bindIndex = 2
        if !reading.isEmpty {
            sqlite3_bind_text(stmt, 2, reading, -1, sqliteTransient)
            sqlite3_bind_text(stmt, 3, reading, -1, sqliteTransient)
            bindIndex = 4
        }
        for (i, source) in defaultSources.enumerated() {
            sqlite3_bind_text(stmt, Int32(i + bindIndex), source, -1, sqliteTransient)
        }
        
        if sqlite3_step(stmt) == SQLITE_ROW {
            // sqlite3_column_text returns NULL for a SQL NULL column; String(cString:) traps on NULL.
            guard let sourcePtr = sqlite3_column_text(stmt, 0),
                  let filePtr = sqlite3_column_text(stmt, 1) else {
                return nil
            }
            let source = String(cString: sourcePtr)
            let file = String(cString: filePtr)
            
            let encodedFile = file.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file
            let url = "http://localhost:\(port)/localaudio/\(source)/\(encodedFile)"
            
            let response: [String: Any] = ["type": "audioSourceList", "audioSources": [["name": source, "url": url]]]
            return try? JSONSerialization.data(withJSONObject: response)
        }
        return nil
    }
    
    // https://github.com/KamWithK/AnkiconnectAndroid/blob/d79d7543df63894cac726f255780369cd0e6b177/app/src/main/java/com/kamwithk/ankiconnectandroid/routing/LocalAudioAPIRouting.java#L238
    private func getAudio(percentEncodedPath: String, to connection: NWConnection) {
        let prefix = "/localaudio/"
        guard percentEncodedPath.hasPrefix(prefix) else {
            send(Data(), status: "404 Not Found", contentType: "text/plain; charset=utf-8", to: connection)
            return
        }
        let tail = String(percentEncodedPath.dropFirst(prefix.count))
        let parts = tail.split(separator: "/", maxSplits: 1)
        // A well-formed request is /localaudio/<source>/<file>. Anything with no second segment
        // (e.g. /localaudio/foo, or a stray LAN probe) must 404, not trap on parts[1].
        guard parts.count >= 2,
              let source = String(parts[0]).removingPercentEncoding,
              let file = String(parts[1]).removingPercentEncoding,
              let dbURL = try? BookStorage.getAppDirectory().appendingPathComponent(Self.localAudioPath) else {
            send(Data(), status: "404 Not Found", contentType: "text/plain; charset=utf-8", to: connection)
            return
        }
        Self.sqliteQueue.async {
            let audioData = Self.queryAudioData(dbURL: dbURL, source: source, file: file)
            Task { @MainActor in
                if let audioData {
                    self.send(audioData, status: "200 OK", contentType: "audio/mpeg", to: connection)
                } else {
                    self.send(Data(), status: "404 Not Found", contentType: "text/plain; charset=utf-8", to: connection)
                }
            }
        }
    }

    private nonisolated static func queryAudioData(dbURL: URL, source: String, file: String) -> Data? {
        var db: OpaquePointer?
        let openStatus = sqlite3_open_v2(dbURL.path(percentEncoded: false), &db, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(db) }
        guard openStatus == SQLITE_OK, db != nil else { return nil }
        
        let sql = "SELECT data FROM android WHERE source = ? AND file = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        
        sqlite3_bind_text(stmt, 1, source, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 2, file, -1, sqliteTransient)
        
        guard sqlite3_step(stmt) == SQLITE_ROW, let bytes = sqlite3_column_blob(stmt, 0) else {
            return nil
        }
        let count = Int(sqlite3_column_bytes(stmt, 0))
        return Data(bytes: bytes, count: count)
    }
    
    private func getCover(to connection: NWConnection) {
        guard let coverData else {
            send(Data(), status: "404 Not Found", contentType: "text/plain; charset=utf-8", to: connection)
            return
        }
        
        send(coverData, status: "200 OK", contentType: "application/octet-stream", to: connection)
    }
    
    private func parseRequest(from requestData: Data) -> Request {
        guard let request = String(data: requestData, encoding: .utf8),
              let firstLine = request.components(separatedBy: "\r\n").first else {
            return Request(path: "/", percentEncodedPath: "/", query: [:])
        }
        
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else {
            return Request(path: "/", percentEncodedPath: "/", query: [:])
        }
        
        let target = String(parts[1])
        let components = URLComponents(string: "http://localhost\(target)")
        
        var query: [String: String] = [:]
        for item in components?.queryItems ?? [] {
            query[item.name] = item.value ?? ""
        }
        
        return Request(
            path: components?.path ?? "/",
            percentEncodedPath: components?.percentEncodedPath ?? "/",
            query: query
        )
    }
    
    private func send(_ body: Data, status: String, contentType: String, to connection: NWConnection) {
        let header =
        "HTTP/1.1 \(status)\r\n" +
        "Content-Type: \(contentType)\r\n" +
        "Content-Length: \(body.count)\r\n" +
        "Connection: close\r\n" +
        "\r\n"
        
        var responseData = Data(header.utf8)
        responseData.append(body)
        
        connection.send(content: responseData, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
    
    private struct Request {
        let path: String
        let percentEncodedPath: String
        let query: [String: String]
    }
}
