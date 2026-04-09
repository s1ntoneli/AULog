import Darwin
import Foundation
import OSLog

public enum AppLogLevel: String, Sendable {
    case debug = "DEBUG"
    case info = "INFO"
    case notice = "NOTICE"
    case warning = "WARN"
    case error = "ERROR"
    case fault = "FAULT"
}

public struct AppLogScope: Sendable {
    public let category: String

    public init(category: String) {
        self.category = category
    }

    public func debug(
        _ message: @autoclosure () -> String,
        metadata: [String: Any] = [:],
        file: String = #fileID,
        function: String = #function,
        line: Int = #line
    ) {
        AppLogger.shared.log(.debug, category: category, message(), metadata: metadata, file: file, function: function, line: line)
    }

    public func info(
        _ message: @autoclosure () -> String,
        metadata: [String: Any] = [:],
        file: String = #fileID,
        function: String = #function,
        line: Int = #line
    ) {
        AppLogger.shared.log(.info, category: category, message(), metadata: metadata, file: file, function: function, line: line)
    }

    public func notice(
        _ message: @autoclosure () -> String,
        metadata: [String: Any] = [:],
        file: String = #fileID,
        function: String = #function,
        line: Int = #line
    ) {
        AppLogger.shared.log(.notice, category: category, message(), metadata: metadata, file: file, function: function, line: line)
    }

    public func warning(
        _ message: @autoclosure () -> String,
        metadata: [String: Any] = [:],
        file: String = #fileID,
        function: String = #function,
        line: Int = #line
    ) {
        AppLogger.shared.log(.warning, category: category, message(), metadata: metadata, file: file, function: function, line: line)
    }

    public func error(
        _ message: @autoclosure () -> String,
        metadata: [String: Any] = [:],
        file: String = #fileID,
        function: String = #function,
        line: Int = #line
    ) {
        AppLogger.shared.log(.error, category: category, message(), metadata: metadata, file: file, function: function, line: line)
    }

    public func fault(
        _ message: @autoclosure () -> String,
        metadata: [String: Any] = [:],
        file: String = #fileID,
        function: String = #function,
        line: Int = #line
    ) {
        AppLogger.shared.log(.fault, category: category, message(), metadata: metadata, file: file, function: function, line: line)
    }
}

@inline(__always)
public func appLog(category: String) -> AppLogScope {
    AppLogScope(category: category)
}

public final class AppLogger: @unchecked Sendable {
    public static let shared = AppLogger()

    public struct Configuration: Sendable {
        public let appName: String
        public let subsystem: String
        public let logsDirectoryURL: URL
        public let enableFileLogging: Bool
        public let redirectStandardStreams: Bool
        public let enableUnifiedLogging: Bool
        public let maxFileSizeBytes: Int64
        public let maxArchivedFiles: Int

        public init(
            appName: String,
            subsystem: String,
            logsDirectoryURL: URL,
            enableFileLogging: Bool,
            redirectStandardStreams: Bool,
            enableUnifiedLogging: Bool,
            maxFileSizeBytes: Int64,
            maxArchivedFiles: Int
        ) {
            self.appName = appName
            self.subsystem = subsystem
            self.logsDirectoryURL = logsDirectoryURL
            self.enableFileLogging = enableFileLogging
            self.redirectStandardStreams = redirectStandardStreams
            self.enableUnifiedLogging = enableUnifiedLogging
            self.maxFileSizeBytes = maxFileSizeBytes
            self.maxArchivedFiles = maxArchivedFiles
        }
    }

    public enum DiagnosticsError: LocalizedError {
        case archiveCreationFailed(status: Int32)

        public var errorDescription: String? {
            switch self {
            case .archiveCreationFailed(let status):
                return "Failed to create diagnostics archive (ditto exit code: \(status))"
            }
        }
    }

    private let queue = DispatchQueue(label: "AULog.AppLogger")
    private let dateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private var configuration: Configuration?
    private var fileHandle: FileHandle?
    private var currentFileSizeBytes: Int64 = 0
    private var loggerCache: [String: Logger] = [:]
    private var hasRedirectedStandardStreams = false
    private var currentSessionIdentifier: String?
    private var currentSessionRotationIndex: Int = 0

    private init() {}

    public func configure(
        appName: String? = nil,
        subsystem: String? = nil,
        logsDirectoryURL: URL? = nil,
        enableFileLogging: Bool = true,
        startNewSession: Bool = false,
        redirectStandardStreams: Bool = true,
        enableUnifiedLogging: Bool = true,
        maxFileSizeBytes: Int64 = 10 * 1_024 * 1_024,
        maxArchivedFiles: Int = 7
    ) {
        queue.sync {
            let resolvedAppName = appName ?? Self.defaultAppName
            let resolvedSubsystem = subsystem ?? Bundle.main.bundleIdentifier ?? resolvedAppName.replacingOccurrences(of: " ", with: ".")
            let resolvedLogsDirectory = logsDirectoryURL ?? Self.defaultLogsDirectoryURL(appName: resolvedAppName)

            configuration = Configuration(
                appName: resolvedAppName,
                subsystem: resolvedSubsystem,
                logsDirectoryURL: resolvedLogsDirectory,
                enableFileLogging: enableFileLogging,
                redirectStandardStreams: redirectStandardStreams,
                enableUnifiedLogging: enableUnifiedLogging,
                maxFileSizeBytes: maxFileSizeBytes,
                maxArchivedFiles: maxArchivedFiles
            )
            loggerCache.removeAll(keepingCapacity: true)
            if startNewSession || currentSessionIdentifier == nil {
                currentSessionIdentifier = Self.archiveTimestamp()
                currentSessionRotationIndex = 0
            }

            prepareLoggingLocked()
            if enableFileLogging, redirectStandardStreams {
                redirectStandardStreamsLocked(force: true)
            }
        }
    }

    public var logsDirectoryURL: URL {
        queue.sync {
            ensureConfiguredLocked()
            return configuration!.logsDirectoryURL
        }
    }

    public var currentLogFileURL: URL {
        queue.sync {
            ensureConfiguredLocked()
            return currentLogFileURLLocked
        }
    }

    public func flush() {
        queue.sync {
            fileHandle?.synchronizeFile()
        }
    }

    public func log(
        _ level: AppLogLevel,
        category: String = "General",
        _ message: String,
        metadata: [String: Any] = [:],
        file: String = #fileID,
        function: String = #function,
        line: Int = #line
    ) {
        let renderedMetadata = stringify(metadata: metadata)
        let renderedMessage = message
        queue.async {
            self.ensureConfiguredLocked()
            let lineText = self.formatLine(
                level: level,
                category: category,
                message: renderedMessage,
                metadata: renderedMetadata,
                file: file,
                function: function,
                line: line
            )
            self.writeLineLocked(lineText)
            self.writeUnifiedLogLocked(level: level, category: category, line: lineText)
        }
    }

    @discardableResult
    public func exportDiagnosticsArchive(
        to destinationURL: URL,
        extraMetadata: [String: Any] = [:]
    ) throws -> URL {
        try queue.sync {
            ensureConfiguredLocked()
            fileHandle?.synchronizeFile()

            let fileManager = FileManager.default
            let archiveURL: URL
            if destinationURL.pathExtension.lowercased() == "zip" {
                archiveURL = destinationURL
            } else {
                archiveURL = destinationURL.appendingPathExtension("zip")
            }

            let tempRoot = fileManager.temporaryDirectory
                .appendingPathComponent("\(configuration!.appName)-diagnostics-\(UUID().uuidString)", isDirectory: true)
            let stagingRoot = tempRoot.appendingPathComponent("\(configuration!.appName)-diagnostics", isDirectory: true)
            try fileManager.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

            let logsDestination = stagingRoot.appendingPathComponent("Logs", isDirectory: true)
            try fileManager.createDirectory(at: logsDestination, withIntermediateDirectories: true)

            let logFiles = try fileManager.contentsOfDirectory(at: configuration!.logsDirectoryURL, includingPropertiesForKeys: nil)
                .filter { !$0.lastPathComponent.hasPrefix(".") }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }

            for logFile in logFiles {
                let target = logsDestination.appendingPathComponent(logFile.lastPathComponent)
                if fileManager.fileExists(atPath: target.path) {
                    try fileManager.removeItem(at: target)
                }
                try fileManager.copyItem(at: logFile, to: target)
            }

            let metadataURL = stagingRoot.appendingPathComponent("diagnostics.json")
            let metadata = diagnosticsMetadata(extraMetadata: extraMetadata)
            let metadataData = try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys])
            try metadataData.write(to: metadataURL, options: .atomic)

            if fileManager.fileExists(atPath: archiveURL.path) {
                try fileManager.removeItem(at: archiveURL)
            }
            let parent = archiveURL.deletingLastPathComponent()
            try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            process.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", stagingRoot.path, archiveURL.path]
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw DiagnosticsError.archiveCreationFailed(status: process.terminationStatus)
            }

            try? fileManager.removeItem(at: tempRoot)
            return archiveURL
        }
    }

    private func prepareLoggingLocked() {
        guard let configuration else { return }
        let fileManager = FileManager.default
        if configuration.enableFileLogging {
            try? fileManager.createDirectory(at: configuration.logsDirectoryURL, withIntermediateDirectories: true)
            reopenLogFileLocked()
            rotateIfNeededLocked(nextWriteBytes: 0)
        } else {
            fileHandle?.synchronizeFile()
            try? fileHandle?.close()
            fileHandle = nil
            currentFileSizeBytes = 0
            try? fileManager.createDirectory(at: configuration.logsDirectoryURL, withIntermediateDirectories: true)
        }
    }

    private func ensureConfiguredLocked() {
        if configuration == nil {
            configuration = Configuration(
                appName: Self.defaultAppName,
                subsystem: Bundle.main.bundleIdentifier ?? Self.defaultAppName.replacingOccurrences(of: " ", with: "."),
                logsDirectoryURL: Self.defaultLogsDirectoryURL(appName: Self.defaultAppName),
                enableFileLogging: true,
                redirectStandardStreams: false,
                enableUnifiedLogging: true,
                maxFileSizeBytes: 10 * 1_024 * 1_024,
                maxArchivedFiles: 7
            )
            prepareLoggingLocked()
        } else if fileHandle == nil {
            prepareLoggingLocked()
        }
    }

    private func reopenLogFileLocked() {
        fileHandle?.synchronizeFile()
        try? fileHandle?.close()
        fileHandle = nil

        let fileManager = FileManager.default
        let logURL = currentLogFileURLLocked
        guard configuration?.enableFileLogging == true else {
            currentFileSizeBytes = 0
            return
        }
        if !fileManager.fileExists(atPath: logURL.path) {
            fileManager.createFile(atPath: logURL.path, contents: nil)
        }
        fileHandle = try? FileHandle(forWritingTo: logURL)
        fileHandle?.seekToEndOfFile()
        currentFileSizeBytes = (try? logURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
    }

    private func rotateIfNeededLocked(nextWriteBytes: Int) {
        guard let configuration else { return }
        guard configuration.enableFileLogging else { return }
        guard currentFileSizeBytes + Int64(nextWriteBytes) > configuration.maxFileSizeBytes else { return }

        fileHandle?.synchronizeFile()
        try? fileHandle?.close()
        fileHandle = nil

        currentSessionRotationIndex += 1
        let archiveURL = configuration.logsDirectoryURL.appendingPathComponent("\(sessionLogPrefixLocked)-\(currentSessionRotationIndex).log")
        if FileManager.default.fileExists(atPath: currentLogFileURLLocked.path) {
            try? FileManager.default.moveItem(at: currentLogFileURLLocked, to: archiveURL)
        }

        cleanupArchivesLocked()
        reopenLogFileLocked()

        if configuration.redirectStandardStreams {
            redirectStandardStreamsLocked(force: true)
        }
    }

    private func cleanupArchivesLocked() {
        guard let configuration else { return }
        let files = (try? FileManager.default.contentsOfDirectory(at: configuration.logsDirectoryURL, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])) ?? []
        let archives = files
            .filter { $0.lastPathComponent.hasPrefix("app-session-") && $0.pathExtension == "log" }
            .sorted {
                let lhs = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rhs = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return lhs > rhs
            }

        for archive in archives.dropFirst(configuration.maxArchivedFiles) {
            try? FileManager.default.removeItem(at: archive)
        }
    }

    private func redirectStandardStreamsLocked(force: Bool = false) {
        guard let configuration else { return }
        guard configuration.enableFileLogging else { return }
        guard force || !hasRedirectedStandardStreams else { return }

        let fd = open(currentLogFileURLLocked.path, O_WRONLY | O_CREAT | O_APPEND, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
        guard fd >= 0 else { return }
        dup2(fd, STDOUT_FILENO)
        dup2(fd, STDERR_FILENO)
        close(fd)
        setvbuf(stdout, nil, _IOLBF, 0)
        setvbuf(stderr, nil, _IONBF, 0)
        hasRedirectedStandardStreams = true

        let bootstrapLine = formatLine(
            level: .notice,
            category: "Logging",
            message: "Redirected stdout/stderr to file logging",
            metadata: [
                "logsDirectory": configuration.logsDirectoryURL.path,
                "currentLog": currentLogFileURLLocked.path
            ],
            file: "AULog/AppLogger",
            function: #function,
            line: #line
        )
        writeLineLocked(bootstrapLine)
    }

    private func writeLineLocked(_ line: String) {
        guard configuration?.enableFileLogging == true else { return }
        guard let data = (line + "\n").data(using: .utf8) else { return }
        rotateIfNeededLocked(nextWriteBytes: data.count)
        fileHandle?.seekToEndOfFile()
        try? fileHandle?.write(contentsOf: data)
        currentFileSizeBytes += Int64(data.count)
    }

    private func writeUnifiedLogLocked(level: AppLogLevel, category: String, line: String) {
        guard configuration?.enableUnifiedLogging == true else { return }
        let logger = loggerCache[category] ?? {
            let newLogger = Logger(subsystem: configuration!.subsystem, category: category)
            loggerCache[category] = newLogger
            return newLogger
        }()

        switch level {
        case .debug:
            logger.debug("\(line, privacy: .public)")
        case .info:
            logger.info("\(line, privacy: .public)")
        case .notice:
            logger.notice("\(line, privacy: .public)")
        case .warning:
            logger.warning("\(line, privacy: .public)")
        case .error:
            logger.error("\(line, privacy: .public)")
        case .fault:
            logger.fault("\(line, privacy: .public)")
        }
    }

    private func formatLine(
        level: AppLogLevel,
        category: String,
        message: String,
        metadata: [String: String],
        file: String,
        function: String,
        line: Int
    ) -> String {
        let timestamp = dateFormatter.string(from: Date())
        let source = "\(file):\(line)"
        let metadataText: String
        if metadata.isEmpty {
            metadataText = ""
        } else {
            metadataText = " | " + metadata
                .sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: " ")
        }
        return "\(timestamp) [\(level.rawValue)] [\(category)] [\(threadLabel)] \(source) \(function) - \(message)\(metadataText)"
    }

    private var sessionLogPrefixLocked: String {
        "app-session-\(currentSessionIdentifier ?? Self.archiveTimestamp())"
    }

    private var currentLogFileURLLocked: URL {
        configuration!.logsDirectoryURL.appendingPathComponent("\(sessionLogPrefixLocked)-current.log")
    }

    private var threadLabel: String {
        if Thread.isMainThread {
            return "main"
        }
        if let name = Thread.current.name, !name.isEmpty {
            return name
        }
        return "bg"
    }

    private func diagnosticsMetadata(extraMetadata: [String: Any]) -> [String: Any] {
        let bundle = Bundle.main
        var metadata: [String: Any] = [
            "appName": configuration?.appName ?? Self.defaultAppName,
            "bundleIdentifier": bundle.bundleIdentifier ?? "unknown",
            "appVersion": bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            "build": bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            "macOSVersion": ProcessInfo.processInfo.operatingSystemVersionString,
            "generatedAt": dateFormatter.string(from: Date()),
            "logsDirectory": configuration?.logsDirectoryURL.path ?? "",
            "currentLogFile": currentLogFileURLLocked.path
        ]
        if !extraMetadata.isEmpty {
            metadata["extra"] = stringify(metadata: extraMetadata)
        }
        return metadata
    }

    private func stringify(metadata: [String: Any]) -> [String: String] {
        metadata.reduce(into: [String: String]()) { partialResult, item in
            partialResult[item.key] = Self.stringify(item.value)
        }
    }

    private static func stringify(_ value: Any) -> String {
        if let value = value as? CustomStringConvertible {
            return value.description
        }
        return String(describing: value)
    }

    private static func defaultLogsDirectoryURL(appName: String) -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent(appName, isDirectory: true)
            .appendingPathComponent("Logs", isDirectory: true)
    }

    private static var defaultAppName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
        ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleExecutable") as? String
        ?? "Application"
    }

    private static func archiveTimestamp(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }
}

public class AULog {
    #if DEBUG
    public static var printLog = true
    #else
    public static var printLog = false
    #endif

    @inline(__always)
    static func log(_ messages: [Any], file: String = #fileID, function: String = #function, line: Int = #line) {
        let message = messages.map { String(describing: $0) }.joined(separator: " ")
        let fileName = URL(fileURLWithPath: file).deletingPathExtension().lastPathComponent
        AppLogger.shared.log(.debug, category: fileName, message, file: file, function: function, line: line)
    }
}

@inline(__always)
public func aulog(_ messages: Any..., file: String = #fileID, function: String = #function, line: Int = #line) {
    AULog.log(messages, file: file, function: function, line: line)
}

@inline(__always)
public func log(_ message: String = "", level: LogLevel = .verbose, file: String = #fileID, function: String = #function, line: Int = #line) {
    AppLogger.shared.log(level.appLogLevel, category: URL(fileURLWithPath: file).deletingPathExtension().lastPathComponent, message, file: file, function: function, line: line)
}

@inline(__always)
public func log(_ level: LogLevel = .verbose, _ message: Any..., file: String = #fileID, function: String = #function, line: Int = #line) {
    let text = message.map { String(describing: $0) }.joined(separator: " ")
    AppLogger.shared.log(level.appLogLevel, category: URL(fileURLWithPath: file).deletingPathExtension().lastPathComponent, text, file: file, function: function, line: line)
}

public enum LogLevel: String {
    case verbose = ""
    case info = "🟣 "
    case node = "🟢 "
    case warning = "🟡 "
    case error = "🔴 "

    fileprivate var appLogLevel: AppLogLevel {
        switch self {
        case .verbose, .node:
            return .debug
        case .info:
            return .info
        case .warning:
            return .warning
        case .error:
            return .error
        }
    }
}
