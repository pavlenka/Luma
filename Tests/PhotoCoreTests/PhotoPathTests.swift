import XCTest
@testable import PhotoCore

final class PhotoPathTests: XCTestCase {
    func testLocalPaths() throws {
        let path = "/tmp/Fotos de José/imagen uno.jpg"
        XCTAssertEqual(try PhotoPathInput.normalize("  \"\(path)\"  "), path)
        XCTAssertEqual(try PhotoPathInput.normalize("'\(path)'"), path)
        XCTAssertEqual(try PhotoPathInput.normalize(URL(fileURLWithPath: path).absoluteString), path)
        XCTAssertEqual(try PhotoPathInput.normalize("~/foto.jpg"), FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("foto.jpg").resolvingSymlinksInPath().path)
    }
    func testRejectsInvalidAndMultiplePaths() {
        for value in ["", "foto.jpg", "https://example.com/a.jpg", "/tmp/a.jpg\n/tmp/b.jpg", "file://server/share/a.jpg", "file:///tmp/a.jpg?x=1"] {
            XCTAssertThrowsError(try PhotoPathInput.normalize(value), value)
        }
    }
    func testDoesNotExecuteShellSyntax() throws {
        XCTAssertEqual(try PhotoPathInput.normalize("/tmp/$(touch forbidden).jpg"), "/tmp/$(touch forbidden).jpg")
    }
}
