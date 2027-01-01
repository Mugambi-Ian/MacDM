import MacDMModels
import Testing

@Test func aPathIsInsideAFolderOnlyBelowItsWholeName() {
    #expect(FolderPath.isInside("/a/b/c", "/a/b"))
    #expect(FolderPath.isInside("/a/b", "/a/b/"))
    #expect(!FolderPath.isInside("/a/bc", "/a/b"))
    #expect(!FolderPath.isInside("/a", "/a/b"))
    #expect(FolderPath.isInside("/a", "/"))
}

@Test func aPathFollowsARenamedFolder() {
    #expect(FolderPath.moved("/a/b/c.zip", from: "/a/b", to: "/a/x") == "/a/x/c.zip")
    #expect(FolderPath.moved("/a/b", from: "/a/b", to: "/a/x") == "/a/x")
    #expect(FolderPath.moved("/a/bc/d", from: "/a/b", to: "/a/x") == nil)
    #expect(FolderPath.moved("/a/b/../b/c", from: "/a/b/", to: "/a/x") == "/a/x/c")
}

@Test func aFolderNameIsOnePlainName() {
    #expect(FolderPath.name("  Games ") == "Games")
    #expect(FolderPath.name("a/b") == nil)
    #expect(FolderPath.name("a:b") == nil)
    #expect(FolderPath.name("") == nil)
    #expect(FolderPath.name("..") == nil)
    #expect(FolderPath.name(".hidden") == nil)
    #expect(FolderPath.name("Part 1.5") == "Part 1.5")
}

@Test func foldersThatOthersRelyOnAreKept() {
    let home = "/Users/someone"
    for path in ["/", "/Users", home, "/Volumes/Disk", home + "/Downloads", home + "/Library/Caches/x", home + "/Desktop"] {
        #expect(FolderPath.isKept(path, home: home), "\(path)")
    }
    for path in [home + "/Downloads/roms", "/Volumes/Disk/films", home + "/work", "/tmp/x"] {
        #expect(!FolderPath.isKept(path, home: home), "\(path)")
    }
    #expect(FolderPath.isKept("/Volumes/Disk/films", home: home, needed: ["/Volumes/Disk/films/new", ""]))
    #expect(!FolderPath.isKept("/Volumes/Disk/films/old", home: home, needed: ["/Volumes/Disk/films/new", ""]))
}
