import Logging

struct GenericPackageLogHandler: LogHandler {
    let messages: TestLockedBox<[String]>
    var metadata: Logger.Metadata = [:]
    var logLevel: Logger.Level = .trace

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(event: LogEvent) {
        messages.withLock { $0.append("\(event.message) \(metadata) \(event.metadata ?? [:]) \(event.error as Any)") }
    }
}
