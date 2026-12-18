import XCTest

import Nimble
import Quick
@testable import Backtrace

final class AttachmentTests: QuickSpec {

    override func spec() {
        describe("Attachments") {
            it("cannot be created from non-existing file") {
                expect(Attachment(filePath: "")).to(beNil())
            }

#if SWIFT_PACKAGE
            let bundle = Bundle.module
#else
            let bundle = Bundle(for: type(of: self))
#endif
            let path = bundle.path(forResource: "test", ofType: "txt")

            it("can be created from existing file") {
                guard let path else { return fail("Missing test.txt") }
                expect(Attachment(filePath: path)).toNot(beNil())
            }

            context("Attachment exists") {
                it("has mime type: text/plain") {
                    guard let path, let attachment = Attachment(filePath: path) else {
                        return fail("Could not load test.txt")
                    }
                    expect(attachment.mimeType).to(equal("text/plain"))
                    expect(attachment.data).toNot(beNil())
                    expect(attachment.filename).to(contain(["attachment_test"]))
                }

                throwingIt("attachment won't init if size is larger than 10 MB") {
                    let path = FileManager.default.temporaryDirectory.appendingPathComponent("11mb.file").path

                    try NSMutableData.init(bytes: [], length: 11 * 1024 * 1024).write(toFile: path)
                    expect { FileManager.default.fileExists(atPath: path)}.to(beTrue())

                    // test reliability, without this test fails intermittently
                    let fileSize = try FileManager.default.attributesOfItem(atPath: path)[.size] as? UInt64
                    expect { fileSize }.toEventually(beGreaterThan(10 * 1024 * 1024))

                    let attachment = Attachment(filePath: path)
                    expect(attachment).to(beNil())
                    try FileManager.default.removeItem(atPath: path)
                }
            }
        }
    }
}
