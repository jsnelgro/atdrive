import CFileMoves
import Foundation

/// A move of a mutable user path must be one no-replace operation. A separate
/// existence check races a save at the destination. Linking and then unlinking
/// races a save at the source. Leave recovery to the journal on unsupported volumes.
enum ExclusiveMove {
    struct Failure: Error, Equatable {
        let code: Int32
    }

    typealias Outcome = Result<Void, Failure>
    typealias Rename = (_ from: String, _ to: String) -> Int32

    static func move(_ from: String, to: String, using rename: Rename = exclusiveRename) -> Outcome {
        let code = rename(from, to)
        return code == 0 ? .success(()) : .failure(Failure(code: code))
    }

    private static func exclusiveRename(_ from: String, _ to: String) -> Int32 {
        atdrive_move_exclusive(from, to) == 0 ? 0 : errno
    }
}
