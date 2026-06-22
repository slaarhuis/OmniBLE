//
//  ConnectionDiagnosticsLogger.swift
//  OmniBLE
//
//  JSONL connection diagnostics log shared with the host iAPS app.
//

import Foundation

public final class ConnectionDiagnosticsLogger {
    public static let shared = ConnectionDiagnosticsLogger()
    public static let enabledUserDefaultsKey = "connectionDiagnosticsEnabled"

    private let queue = DispatchQueue(label: "com.OmniBLE.connectionDiagnosticsLogger")
    private let lock = NSLock()
    private var sessionId: String?
    private let fileManager = FileManager.default

    private init() {}

    /// When the user has never set the toggle, default ON for JIT keep-alive modes.
    public static var isEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: enabledUserDefaultsKey) == nil {
                return Storage.shared.podKeepAlive.value.usesJustInTimePolicy
            }
            return UserDefaults.standard.bool(forKey: enabledUserDefaultsKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: enabledUserDefaultsKey)
        }
    }

    public static var hasExplicitUserPreference: Bool {
        UserDefaults.standard.object(forKey: enabledUserDefaultsKey) != nil
    }

    public var currentSessionId: String? {
        lock.lock()
        defer { lock.unlock() }
        return sessionId
    }

    @discardableResult
    public func startDisconnectSession(podUUID: String) -> String {
        lock.lock()
        let id = UUID().uuidString
        sessionId = id
        lock.unlock()
        return id
    }

    public func clearSession() {
        lock.lock()
        sessionId = nil
        lock.unlock()
    }

    public func log(layer: String, event: String, podUUID: String? = nil, fields: [String: Any] = [:]) {
        guard Self.isEnabled else { return }
        queue.async {
            self.write(layer: layer, event: event, podUUID: podUUID, fields: fields)
        }
    }

    public static var logFile: String {
        getDocumentsDirectory().appendingPathComponent("logs/connection_log.txt").path
    }

    public static var logFilePrev: String {
        getDocumentsDirectory().appendingPathComponent("logs/connection_log_prev.txt").path
    }

    public static var logDir: String {
        getDocumentsDirectory().appendingPathComponent("logs").path
    }

    public static func logFileURLs() -> [URL] {
        var urls: [URL] = []
        let fm = FileManager.default
        if fm.fileExists(atPath: logFile) {
            urls.append(URL(fileURLWithPath: logFile))
        }
        if fm.fileExists(atPath: logFilePrev) {
            urls.append(URL(fileURLWithPath: logFilePrev))
        }
        return urls
    }

    public static func getDocumentsDirectory() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    // MARK: - Private

    private static let dateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private func write(layer: String, event: String, podUUID: String?, fields: [String: Any]) {
        let now = Date()
        rotateIfNeeded(at: now)

        lock.lock()
        let activeSessionId = sessionId
        lock.unlock()

        var envelope: [String: Any] = [
            "ts": Self.dateFormatter.string(from: now),
            "layer": layer,
            "event": event,
            "podKeepAlive": Storage.shared.podKeepAlive.value.title,
            "allowIdleLapse": Storage.shared.allowIdleLapse.value,
            "appForeground": !Storage.shared.inBackground.value,
            "fields": fields
        ]

        if let activeSessionId = activeSessionId {
            envelope["sessionId"] = activeSessionId
        }
        if let podUUID = podUUID {
            envelope["podUUID"] = podUUID
        }

        guard JSONSerialization.isValidJSONObject(envelope),
              let data = try? JSONSerialization.data(withJSONObject: envelope, options: []),
              var line = String(data: data, encoding: .utf8)
        else {
            return
        }

        line.append("\n")
        guard let lineData = line.data(using: .utf8) else { return }
        try? lineData.append(fileURL: URL(fileURLWithPath: Self.logFile))
    }

    private func rotateIfNeeded(at now: Date) {
        let startOfDay = Calendar.current.startOfDay(for: now)

        if !fileManager.fileExists(atPath: Self.logDir) {
            try? fileManager.createDirectory(atPath: Self.logDir, withIntermediateDirectories: false, attributes: nil)
        }

        if !fileManager.fileExists(atPath: Self.logFile) {
            fileManager.createFile(atPath: Self.logFile, contents: nil, attributes: [.creationDate: startOfDay])
            return
        }

        if let attributes = try? fileManager.attributesOfItem(atPath: Self.logFile),
           let creationDate = attributes[.creationDate] as? Date,
           creationDate < startOfDay
        {
            try? fileManager.removeItem(atPath: Self.logFilePrev)
            try? fileManager.moveItem(atPath: Self.logFile, toPath: Self.logFilePrev)
            fileManager.createFile(atPath: Self.logFile, contents: nil, attributes: [.creationDate: startOfDay])
        }
    }
}

private extension Data {
    func append(fileURL: URL) throws {
        if let fileHandle = FileHandle(forWritingAtPath: fileURL.path) {
            defer { fileHandle.closeFile() }
            fileHandle.seekToEndOfFile()
            fileHandle.write(self)
        } else {
            try write(to: fileURL, options: .atomic)
        }
    }
}
