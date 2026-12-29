import CFileMoves
import Foundation

/// Renames a file or folder, never replacing what's already at the new path.
///
/// One system call does that, but not on every filesystem (NFS and 9p refuse it on Linux; so do
/// some volumes on a Mac). So there are several ways, best first. Each either decides the move or
/// says that it can't be done that way here, having changed nothing, and then the next is tried.
enum ExclusiveMove {
    /// Why a move failed, as `errno`. Both paths are then as they were.
    struct Failure: Error, Equatable {
        let code: Int32
    }

    typealias Outcome = Result<Void, Failure>
    /// `nil`: not possible this way here.
    typealias Way = @Sendable (_ from: String, _ to: String) -> Outcome?

    static let ways: [Way] = [exclusiveRename, linkFile, claimFolder]

    static func move(_ from: String, to: String, ways: [Way] = ways) -> Outcome {
        for way in ways {
            if let outcome = way(from, to) { return outcome }
        }
        return checkedRename(from, to)
    }

    // MARK: Ways

    /// The kernel does it in one step.
    static let exclusiveRename: Way = { from, to in
        guard atdrive_move_exclusive(from, to) != 0 else { return .success(()) }
        let code = errno
        return unsupported.contains(code) ? nil : .failure(Failure(code: code))
    }

    /// A file: `linkat` never replaces anything, so the file gets its new name, then loses the old.
    /// (Not `link`: on a Mac it links what a symlink points to, not the symlink.)
    static let linkFile: Way = { from, to in
        guard !LocalFS.isFolder(from) else { return nil }
        guard linkat(AT_FDCWD, from, AT_FDCWD, to, 0) == 0 else {
            let code = errno
            // EPERM: no hard links here (exFAT), or not to a file of someone else's.
            return code == EPERM || unsupported.contains(code) ? nil : .failure(Failure(code: code))
        }
        guard unlink(from) == 0 else {
            let code = errno
            unlink(to)
            return .failure(Failure(code: code))
        }
        return .success(())
    }

    /// A folder: `mkdir` never replaces anything either, so it claims the new path. A rename may
    /// then replace that folder, but only while it's empty.
    static let claimFolder: Way = { from, to in
        guard LocalFS.isFolder(from) else { return nil }
        guard mkdir(to, 0o700) == 0 else { return .failure(Failure(code: errno)) }
        guard rename(from, to) != 0 else { return .success(()) }
        let code = errno
        // If the claim can't be taken back, something was put in it: it's theirs now.
        return rmdir(to) == 0 ? nil : .failure(Failure(code: code))
    }

    /// The last resort, for where nothing above works: looks, then renames. Something put there
    /// in between, a moment, would be replaced.
    private static func checkedRename(_ from: String, _ to: String) -> Outcome {
        var info = stat()
        guard lstat(to, &info) != 0 else { return .failure(Failure(code: EEXIST)) }
        guard errno == ENOENT, rename(from, to) == 0 else { return .failure(Failure(code: errno)) }
        return .success(())
    }

    /// How a filesystem or a kernel says it doesn't have an operation.
    private static let unsupported: Set<Int32> = [EINVAL, ENOSYS, ENOTSUP, EOPNOTSUPP]
}
