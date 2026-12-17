import XCTest

import Nimble
import Quick
@testable import Backtrace

final class BacktraceFileManagerTests: QuickSpec {

    // swiftlint:disable function_body_length
    override func spec() {
        describe("File manager") {
            describe("Excluding from backup") {
                throwingContext("given non-existing") {
                    it("throws an error") {
                        let nonExistingFile = URL(fileURLWithPath: "nonExistingFile")
                        expect {
                            try BacktraceFileManager.excludeFromBackup(nonExistingFile)
                        }.to(throwError(FileError.fileNotExists))
                    }
                    throwingContext("given URL file") {
                        it("throws an error") {
                            guard let httpUrl = URL(string: "http://backtrace.io") else { fail(); return }
                            expect {
                                try BacktraceFileManager.excludeFromBackup(httpUrl)
                            }.to(throwError(FileError.unsupportedScheme))
                        }
                    }
                    throwingContext("given existing file") {
                        it("excludes file from backup") {
#if SWIFT_PACKAGE
                            guard let url = Bundle.module.url(forResource: "test", withExtension: "txt") else { fail(); return }
#else
                            let bundle = Bundle(for: type(of: self))
                            guard let path = bundle.path(forResource: "test", ofType: "txt") else { fail(); return }
                            let url = URL(fileURLWithPath: path)
#endif
                            // An installed XCTest bundle may be signed/read-only.
                            let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                            try FileManager.default.copyItem(at: url, to: copy)
                            defer { try? FileManager.default.removeItem(at: copy) }
                            expect {
                                try BacktraceFileManager.excludeFromBackup(copy)
                            }.toNot(throwError())
                        }
                    }
                }
            }
            describe("Checking size of file") {
                throwingContext("given non-existing file") {
                    it("throws an error") {
                        let nonExistingFile = URL(fileURLWithPath: "nonExistingFile")
                        expect {
                            try BacktraceFileManager.sizeOfFile(at: nonExistingFile)
                        }.to(throwError(FileError.fileNotExists))
                    }
                }
                throwingContext("given URL file") {
                    it("throws an error") {
                        guard let httpUrl = URL(string: "http://backtrace.io") else { fail(); return }
                        expect {
                            try BacktraceFileManager.sizeOfFile(at: httpUrl)
                        }.to(throwError(FileError.unsupportedScheme))
                    }
                    throwingContext("given existing file") {
                        it("gets the size of a file") {

                            
                            
#if SWIFT_PACKAGE
                            guard let url = Bundle.module.url(forResource: "test", withExtension: "txt") else { fail(); return }
#else
                            let bundle = Bundle(for: type(of: self))
                            guard let path = bundle.path(forResource: "test", ofType: "txt") else { fail(); return }
                            let url = URL(fileURLWithPath: path)
#endif
                            
                            

                            expect {
                                try BacktraceFileManager.sizeOfFile(at: url)
                            }.toNot(throwError())
                        }
                    }
                }
            }
        }
    }
    // swiftlint:enable function_body_length
}
