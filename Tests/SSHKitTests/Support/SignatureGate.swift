#if os(macOS) || os(Linux)
/// Holds every caller of `arrive()` until `count` of them have arrived, so a test knows that
/// many requests were in hand at once.
actor SignatureGate {
    private let count: Int
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(count: Int) {
        self.count = count
    }

    func arrive() async {
        guard waiting.count + 1 < count else {
            for continuation in waiting {
                continuation.resume()
            }
            waiting = []
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }
}
#endif
