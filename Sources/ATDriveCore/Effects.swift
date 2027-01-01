import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Before a retry or fallback, let both Swift and transport cancellation escape.
func checkCancellation(_ error: Error) throws {
    if error is CancellationError || (error as? URLError)?.code == .cancelled { throw error }
    try Task.checkCancellation()
}

/// Hold an outcome while another effect (such as closing a file) still has to run.
func attempt<Value>(_ operation: () async throws -> Value) async -> Result<Value, Error> {
    do { return .success(try await operation()) }
    catch { return .failure(error) }
}

extension Result where Failure == Error {
    /// Preserve the original error for get(), recovery or a deliberate fallback.
    @discardableResult
    func logged(_ operation: StaticString) -> Self {
        if case .failure(let error) = self { logFailure(error, during: operation) }
        return self
    }
}

/// Descriptions and associated values can contain paths, account identifiers or links.
/// Record a static operation and error category without writing any of those to stderr.
func failureSummary(_ error: Error, during operation: StaticString) -> String {
    let code = (error as NSError).code
    return "ATDrive: \(operation) failed (\(type(of: error)), code \(code))"
}

func logFailure(_ error: Error, during operation: StaticString) {
    let line = failureSummary(error, during: operation) + "\n"
    FileHandle.standardError.write(Data(line.utf8))
}
