import Foundation

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// An exclusive, non-blocking lock on a file (`flock`). Two open copies of Personal AI share one
/// database; only the copy that holds the scheduler lock runs scheduled tasks, so a due task runs
/// once. The kernel drops the lock when the descriptor closes, so a copy that quits or crashes
/// releases it, and another copy can take it on its next check.
///
/// `flock` locks belong to an open file description: two `InstanceLock`s on the same file
/// exclude each other even inside one process.
public final class InstanceLock: @unchecked Sendable {
    public let url: URL
    private let mutex = NSLock()
    /// The open lock file while the lock is held, else -1. Guarded by `mutex`.
    private var descriptor: Int32 = -1

    public init(url: URL) {
        self.url = url
    }

    deinit {
        release()
    }

    /// Whether this object holds the lock.
    public var isHeld: Bool {
        mutex.lock()
        defer { mutex.unlock() }
        return descriptor >= 0
    }

    /// Takes the lock if nobody else holds it, without waiting. Returns whether this object holds
    /// the lock afterwards (true again if it already did).
    @discardableResult
    public func tryAcquire() -> Bool {
        mutex.lock()
        defer { mutex.unlock() }
        if descriptor >= 0 { return true }
        // O_CLOEXEC: shell commands started by the app must not inherit the lock and keep it
        // after the app quits.
        let opened = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard opened >= 0 else { return false }
        guard flock(opened, LOCK_EX | LOCK_NB) == 0 else {
            close(opened)
            return false
        }
        descriptor = opened
        return true
    }

    /// Gives the lock up. Quitting does the same.
    public func release() {
        mutex.lock()
        defer { mutex.unlock() }
        guard descriptor >= 0 else { return }
        _ = flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }
}
