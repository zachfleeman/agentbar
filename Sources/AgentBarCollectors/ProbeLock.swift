import Foundation
import AgentBarCore

/// LimitsCache.lock() for an async probe: holds the cache's flock across the
/// request, so concurrent runs ask a service once. flock belongs to the open
/// file, not a thread, so awaiting while holding it is safe. A lock file that
/// can't be trusted leaves the probe unlocked, as withExclusiveLock does: the
/// lock only dedups runs.
enum ProbeLock {
    enum Outcome<T> {
        /// Another run's answer, found once the lock was held, stands in.
        case reused
        case probed(T)
    }

    static func with<T>(_ cache: LimitsCache, _ body: () async -> T) async -> T {
        let fd = openLock(cache.url.deletingPathExtension().appendingPathExtension("lock"))
        defer { if fd >= 0 { close(fd) } }
        return await body()
    }

    private static func openLock(_ url: URL) -> Int32 {
        let flags = O_WRONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        var fd = open(url.path, flags | O_EXCL, 0o600)
        if fd < 0 && errno == EEXIST { fd = open(url.path, flags) }
        guard fd >= 0 else { return -1 }
        var info = stat()
        if fstat(fd, &info) != 0 || (info.st_mode & S_IFMT) != S_IFREG || info.st_nlink == 0
            || info.st_uid != geteuid() || (info.st_mode & 0o022) != 0 || flock(fd, LOCK_EX) != 0 {
            close(fd)
            return -1
        }
        return fd
    }
}
