import Foundation
import GRDB
import Testing
@testable import PrimuseKit

@Suite("Library catalog write failure classification")
struct LibraryCatalogWriteFailureTests {
    @Test("Busy, full and I/O result codes are transient, extended codes included")
    func transientCodes() {
        for code in [ResultCode.SQLITE_BUSY, .SQLITE_FULL, .SQLITE_IOERR, .SQLITE_IOERR_WRITE, .SQLITE_BUSY_SNAPSHOT] {
            #expect(LibraryCatalogWriteFailure.isTransient(DatabaseError(resultCode: code)))
        }
    }

    @Test("Constraint, corruption, read-only and non-database errors are not transient")
    func permanentCodes() {
        for code in [ResultCode.SQLITE_CONSTRAINT, .SQLITE_CORRUPT, .SQLITE_NOTADB, .SQLITE_READONLY, .SQLITE_MISUSE] {
            #expect(!LibraryCatalogWriteFailure.isTransient(DatabaseError(resultCode: code)))
        }
        #expect(!LibraryCatalogWriteFailure.isTransient(LibraryCatalogError.corruptRow))
        #expect(!LibraryCatalogWriteFailure.isTransient(CancellationError()))
    }

    @Test("The test helpers classify as named")
    func helpers() {
        #expect(LibraryCatalogWriteFailure.isTransient(LibraryCatalogWriteFailure.makeTransientErrorForTesting()))
        #expect(!LibraryCatalogWriteFailure.isTransient(LibraryCatalogWriteFailure.makePermanentErrorForTesting()))
    }
}
