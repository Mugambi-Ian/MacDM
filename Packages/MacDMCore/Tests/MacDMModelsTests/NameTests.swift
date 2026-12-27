import Foundation
import Testing
@testable import MacDMModels

@Test(arguments: [
    ("a.mp4", .video), ("a.M4V", .video), ("a.mkv", .video), ("a.MOV", .video), ("a.avi", .video), ("a.webm", .video),
    ("a.ts", .video), ("a.m2ts", .video), ("a.3gp", .video), ("a.ogv", .video),
    ("a.mp3", .music), ("a.M4A", .music), ("a.flac", .music), ("a.wav", .music), ("a.opus", .music), ("a.midi", .music),
    ("a.pdf", .documents), ("A.PDF", .documents), ("a.docx", .documents), ("a.xlsx", .documents), ("a.key", .documents),
    ("a.md", .documents), ("a.epub", .documents), ("a.csv", .documents), ("a.odp", .documents),
    ("a.zip", .archives), ("a.ZIP", .archives), ("a.rar", .archives), ("a.7z", .archives), ("a.tar", .archives),
    ("a.tar.gz", .archives), ("a.tgz", .archives), ("a.tar.xz", .archives), ("a.zst", .archives), ("a.iso", .archives),
    ("x.part03.rar", .archives), ("x.PART03.RAR", .archives), ("x.7z.001", .archives), ("x.zip.001", .archives),
    ("x.001", .archives), ("x.999", .archives), ("x.000", .other), ("x.r00", .archives), ("x.R99", .archives),
    ("x.r100", .other), ("x.z01", .archives), ("x.Z99", .archives), ("x.z00", .other), ("x.0001", .other),
    ("a.dmg", .apps), ("a.PKG", .apps), ("a.exe", .apps), ("a.apk", .apps), ("a.AppImage", .apps), ("a.jar", .apps),
    ("a.jpg", .images), ("a.JPEG", .images), ("a.png", .images), ("a.heic", .images), ("a.svg", .images), ("a.psd", .images),
    ("a.mp4.macdmpart", .video), ("x.part01.rar.macdmpart", .archives), ("a.macdmpart", .other),
    ("a.xyz", .other), ("a", .other), ("", .other), ("a.", .other), (".zip", .other), ("zip", .other),
    ("no.such.thing", .other), ("naïve 文件.mp4", .video), ("a.r٠١", .other),
] as [(String, MacDMModels.Category)])
func S7_classify(name: String, expected: MacDMModels.Category) {
    #expect(MacDMModels.Category.classify(fileName: name) == expected)
}

@Test(arguments: [
    ("file.zip", "file.zip"),
    ("a/b:c.zip", "a-b-c.zip"),
    ("../../etc/passwd", "-..-etc-passwd"),
    ("..", "download"), (".", "download"), ("", "download"), (" . . ", "download"), ("\u{0}\u{1}", "download"),
    (".bashrc", "bashrc"), ("...x.zip", "x.zip"), ("  name.txt.  ", "name.txt"),
    ("a\u{0}b\nc\td.txt", "abcd.txt"), ("tab\u{7F}\u{85}.txt", "tab.txt"),
    ("invoice\u{202E}fdp.exe", "invoicefdp.exe"),
    ("👨‍👩‍👧‍👦 family.jpg", "👨‍👩‍👧‍👦 family.jpg"),
    ("naïve 文件.pdf", "naïve 文件.pdf"),
    ("x.part01.rar", "x.part01.rar"),
])
func S8_sanitise(name: String, expected: String) {
    #expect(FileName.sanitise(name) == expected)
}

@Test func S8_longNamesKeepTheirEnding() {
    let long = FileName.sanitise(String(repeating: "a", count: 300) + ".zip")
    #expect(long.utf8.count == 255 && long.hasSuffix("a.zip"))

    let volume = FileName.sanitise(String(repeating: "a", count: 300) + ".part01.rar")
    #expect(volume.utf8.count == 255 && volume.hasSuffix("a.part01.rar"))

    // Four-byte characters are never cut in half.
    let emoji = FileName.sanitise(String(repeating: "🎬", count: 80) + ".mp4")
    #expect(emoji.utf8.count <= 255 && emoji.hasSuffix("🎬.mp4") && !emoji.contains("\u{FFFD}"))

    // One enormous grapheme.
    let zalgo = FileName.sanitise("a" + String(repeating: "\u{0301}", count: 400) + ".txt")
    #expect(zalgo.utf8.count <= 255 && zalgo.hasSuffix(".txt"))

    // An "extension" too long to be one.
    let prose = FileName.sanitise("a." + String(repeating: "b", count: 300))
    #expect(prose.utf8.count == 255)

    #expect(FileName.sanitise(String(repeating: "x", count: 255)).utf8.count == 255)
}

@Test func S8_sanitiseFuzz() {
    var random = SystemRandomNumberGenerator()
    let alphabet: [Character] = ["a", "é", ".", ".", " ", "/", ":", "\u{0}", "\n", "🎬", "9", "r", "\u{202E}", "\u{301}", "-"]
    for _ in 0..<5_000 {
        let name = String((0..<Int.random(in: 0...400, using: &random)).map { _ in alphabet.randomElement(using: &random)! })
        let safe = FileName.sanitise(name)
        #expect(!safe.isEmpty && safe != "." && safe != ".." && safe.utf8.count <= 255)
        #expect(!safe.contains("/") && !safe.contains(":") && !safe.unicodeScalars.contains("\u{0}"))
        #expect(FileName.sanitise(safe) == safe)
        #expect(FileName.partFileName(for: safe, attempt: 3).utf8.count <= 255)
    }
}

@Test(arguments: [
    ("a.zip", [], "a.zip"),
    ("a.zip", ["a.zip"], "a (1).zip"),
    ("a.zip", ["A.ZIP"], "a (1).zip"),
    ("a.zip", ["a.zip", "a (1).zip", "a (3).zip"], "a (2).zip"),
    ("a", ["a"], "a (1)"),
    ("x.part01.rar", ["x.part01.rar"], "x (1).part01.rar"),
    ("X.Part1.RAR", ["x.part1.rar"], "X (1).Part1.RAR"),
    ("x.7z.001", ["x.7z.001"], "x (1).7z.001"),
    ("x.zip.002", ["x.zip.002"], "x (1).zip.002"),
    ("x.r00", ["x.r00"], "x (1).r00"),
    ("x.tar.gz", ["x.tar.gz"], "x.tar (1).gz"),
    ("v1.2 final", ["v1.2 final"], "v1.2 final (1)"),
] as [(String, Set<String>, String)])
func S8_deduplicated(name: String, existing: Set<String>, expected: String) {
    #expect(FileName.deduplicated(name, in: existing) == expected)
}

@Test func S8_deduplicatedLongNameStillFits() {
    let name = FileName.sanitise(String(repeating: "a", count: 300) + ".zip")
    let next = FileName.deduplicated(name, in: [name])
    #expect(next.utf8.count == 255 && next.hasSuffix("a (1).zip"))
}

@Test func S8_deduplicatedOnDisk() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "macdm-tests-\(UUID())", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    #expect(FileName.deduplicated("50% a.zip", in: folder) == "50% a.zip")
    try Data().write(to: folder.appending(path: "50% a.zip"))
    // A link to nowhere still occupies its name.
    try FileManager.default.createSymbolicLink(atPath: folder.appending(path: "50% a (1).zip").path, withDestinationPath: "/nonexistent")
    #expect(FileName.deduplicated("50% a.zip", in: folder) == "50% a (2).zip")
}

@Test func partFileNames() {
    #expect(FileName.partFileName(for: "a.zip") == "a.zip.macdmpart")
    #expect(FileName.partFileName(for: "a.zip", attempt: 2) == "a.zip (2).macdmpart")
}

@Test(arguments: [
    ("x.part1.rar", "x", 1, .partNRar), ("x.part01.rar", "x", 1, .partNRar), ("X.PART0012.RAR", "X", 12, .partNRar),
    ("a.b.part3.rar", "a.b", 3, .partNRar), ("x.part12345.rar", "x.part12345", 0, .rNN), ("x.part.rar", "x.part", 0, .rNN),
    ("x.rar", "x", 0, .rNN), ("x.r00", "x", 1, .rNN), ("x.R15", "x", 16, .rNN), ("x.r100", "x", 101, .rNN),
    ("x.7z.001", "x.7z", 1, .sevenZipNNN), ("X.7Z.010", "X.7Z", 10, .sevenZipNNN),
    ("x.zip.001", "x.zip", 1, .zipNNN), ("x.ZIP.999", "x.ZIP", 999, .zipNNN),
    ("x.z01", "x", 1, .zNN), ("x.Z12", "x", 12, .zNN), ("x.zip", "x", ArchiveSet.lastIndex, .zNN),
    ("x.001", "x", 1, .genericSplit), ("movie.mkv.002", "movie.mkv", 2, .genericSplit), (".7z.001", ".7z", 1, .genericSplit),
] as [(String, String, Int, ArchiveSet.Style)])
func archiveSetIdentify(name: String, base: String, index: Int, style: ArchiveSet.Style) throws {
    let member = try #require(ArchiveSet.identify(fileName: name))
    #expect(member == (base, index, style))
}

@Test(arguments: ["", "x", "x.7z", "x.tar.gz", "x.r1", "x.r1000", "x.z1", "x.z001", "x.01", "x.0001", ".rar", ".001", "x.", "x.rar.txt", "x.r٠١", "part1.rar.bak"])
func archiveSetNegatives(name: String) {
    #expect(ArchiveSet.identify(fileName: name) == nil)
}

@Test func archiveSetIDs() {
    let first = ArchiveSet.setID(fileName: "X.part1.rar", directory: "/tmp/D", siblings: [])
    #expect(first?.count == 16)
    #expect(first == ArchiveSet.setID(fileName: "x.part02.rar", directory: "/tmp/d", siblings: []))
    #expect(first != ArchiveSet.setID(fileName: "x.part1.rar", directory: "/tmp/e", siblings: []))
    // A lone archive is not a set until another volume turns up.
    #expect(ArchiveSet.setID(fileName: "x.rar", directory: "/tmp", siblings: ["x.rar", "y.r00", "x.zip"]) == nil)
    #expect(ArchiveSet.setID(fileName: "x.rar", directory: "/tmp", siblings: ["X.r00"]) == ArchiveSet.setID(fileName: "x.r00", directory: "/tmp", siblings: []))
    #expect(ArchiveSet.setID(fileName: "x.zip", directory: "/tmp", siblings: []) == nil)
    #expect(ArchiveSet.setID(fileName: "x.zip", directory: "/tmp", siblings: ["x.z01"]) != nil)
}

@Test(arguments: [
    ("https://example.com/a.zip", ["https://example.com/a.zip"]),
    ("see https://example.com/a.zip, and http://b.example/c.", ["https://example.com/a.zip", "http://b.example/c"]),
    ("https://a.example/1\nhttps://a.example/2\r\nhttps://a.example/1\n", ["https://a.example/1", "https://a.example/2"]),
    ("(https://example.com/x)", ["https://example.com/x"]),
    ("https://example.com/Foo_(bar)", ["https://example.com/Foo_(bar)"]),
    ("<a href=\"https://example.com/x?a=1&b=2\">", ["https://example.com/x?a=1&b=2"]),
    ("https://example.com/a%20b.zip!", ["https://example.com/a%20b.zip"]),
    ("http://127.0.0.1:8080/f/x?size=1", ["http://127.0.0.1:8080/f/x?size=1"]),
    ("HTTPS://EXAMPLE.COM/A.ZIP", ["HTTPS://EXAMPLE.COM/A.ZIP"]),
    ("example.com/a.zip www.example.com", []),
    ("ftp://example.com/a mailto:a@example.com file:///etc/passwd javascript:alert(1)", []),
    ("", []), ("nothing here", []),
] as [(String, [String])])
func urlExtraction(text: String, expected: [String]) {
    #expect(URLExtraction.urls(in: text).map(\.absoluteString) == expected)
}

/// Signed links run to thousands of characters. None may be cut.
@Test(arguments: [300, 600, 2000, 8000])
func longLinksSurviveWhole(length: Int) {
    let start = "https://files.example.com/a.zip?signature="
    let room = length - start.count
    let link = start + String(repeating: "aB3%2F", count: room / 6) + String(repeating: "z", count: room % 6)
    #expect(link.count == length)
    for text in [link, "see \(link), then", "(\(link))", "<a href=\"\(link)\">", "one\n\(link)\nhttp://b.example/x"] {
        #expect(URLExtraction.urls(in: text).first?.absoluteString == link)
    }
}

@Test func aLinkTooLongToBeRealIsDroppedNotCut() {
    let link = "https://example.com/" + String(repeating: "a", count: URLExtraction.maximumLength)
    #expect(URLExtraction.urls(in: link + " http://b.example/x").map(\.absoluteString) == ["http://b.example/x"])
}

@Test(arguments: [
    ("https://a.example/go?next=https://b.example/x", ["https://a.example/go?next=https://b.example/x"]),
    ("https://a.example/1,https://a.example/2;https://a.example/3", ["https://a.example/1", "https://a.example/2", "https://a.example/3"]),
    ("url=https://a.example/1", ["https://a.example/1"]),
    ("“https://a.example/1”", ["https://a.example/1"]),
    ("xhttps://a.example/1", []),
    ("https://", []), ("https://)))))", []),
    ("[link](https://a.example/1)", ["https://a.example/1"]),
] as [(String, [String])])
func urlExtractionEdges(text: String, expected: [String]) {
    #expect(URLExtraction.urls(in: text).map(\.absoluteString) == expected)
}

@Test func urlPrivacy() {
    let url = URL(string: "https://me:p%40ss@example.com:8443/a%20b?token=1#x")!
    let (clean, authorization) = url.separatingUserInfo()
    #expect(clean.absoluteString == "https://example.com:8443/a%20b?token=1#x")
    #expect(authorization == JobSecrets.basic(user: "me", password: "p@ss"))
    #expect(url.redacted == "https://example.com:8443/a%20b")
    #expect(clean.separatingUserInfo().authorization == nil)
    #expect(!URL(string: "https:///x")!.isWebURL && !URL(string: "ftp://a/x")!.isWebURL)
}
