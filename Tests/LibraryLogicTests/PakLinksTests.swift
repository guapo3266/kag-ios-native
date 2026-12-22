import XCTest
@testable import LibraryLogic

final class PakLinksTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("PakLinksTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    private func file(_ name: String, _ text: String = "game") throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func link(_ url: URL) throws -> PakLinks.Link {
        PakLinks.Link(name: url.lastPathComponent, bookmark: try PakLinks.bookmark(for: url))
    }

    private func isGame(_ url: URL) -> Bool {
        (try? Data(contentsOf: url)) == Data("game".utf8)
    }

    /// The whole point: a file out of reach for a while keeps its place, also after closing the app.
    func testLinkSurvivesWhileItsFileIsAway() throws {
        let url = try file("one.pak")
        var links = PakLinks()
        links.add(try link(url))
        XCTAssertEqual(links.resolve(accepts: isGame).found.map(\.name), ["one.pak"])

        try FileManager.default.removeItem(at: url)
        for _ in 0..<3 {
            let away = links.resolve(accepts: isGame)
            XCTAssertTrue(away.found.isEmpty)
            XCTAssertEqual(away.missing, ["one.pak"])
            links = PakLinks(stored: links.stored)
        }

        _ = try file("one.pak")
        let back = links.resolve(accepts: isGame)
        XCTAssertEqual(back.found.map(\.name), ["one.pak"])
        XCTAssertTrue(back.missing.isEmpty)
    }

    func testOneBadLinkDoesNotTakeTheOthers() throws {
        var links = PakLinks()
        links.add(PakLinks.Link(name: "broken.pak", bookmark: Data("not a bookmark".utf8)))
        links.add(try link(try file("good.pak")))
        let result = links.resolve(accepts: isGame)
        XCTAssertEqual(result.found.map(\.name), ["good.pak"])
        XCTAssertEqual(result.missing, ["broken.pak"])
        XCTAssertEqual(links.links.map(\.name), ["broken.pak", "good.pak"])
        XCTAssertEqual(links.links[0].bookmark, Data("not a bookmark".utf8))
    }

    func testFileThatIsNoLongerAGameIsMissing() throws {
        let url = try file("one.pak")
        var links = PakLinks()
        links.add(try link(url))
        _ = try file("one.pak", "something else")
        XCTAssertEqual(links.resolve(accepts: isGame).missing, ["one.pak"])
        XCTAssertEqual(links.links.count, 1)
    }

    func testChoosingTheFileAgainReplacesItsLink() throws {
        var links = PakLinks()
        links.add(PakLinks.Link(name: "One.pak", bookmark: Data("not a bookmark".utf8)))
        links.add(try link(try file("one.pak")))
        XCTAssertEqual(links.links.count, 1)
        XCTAssertEqual(links.resolve(accepts: isGame).found.map(\.name), ["one.pak"])
    }

    func testOnlyThePlayerRemovesALink() throws {
        var links = PakLinks()
        links.add(try link(try file("one.pak")))
        links.add(try link(try file("two.pak")))
        links.remove("ONE.pak")
        XCTAssertEqual(links.links.map(\.name), ["two.pak"])
    }

    func testLinksWithoutANameAreTakenOver() throws {
        let url = try file("old.pak")
        let old = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        var links = PakLinks(stored: [], bookmarks: [old, Data("not a bookmark".utf8)])
        XCTAssertEqual(links.links.map(\.name), ["old.pak"])
        XCTAssertEqual(links.resolve(accepts: isGame).found.map(\.name), ["old.pak"])
    }

    func testDamagedEntriesAreSkipped() {
        let links = PakLinks(stored: [["name": "one.pak"], ["bookmark": Data()], ["name": 3, "bookmark": Data()], [:]])
        XCTAssertTrue(links.links.isEmpty)
    }
}
