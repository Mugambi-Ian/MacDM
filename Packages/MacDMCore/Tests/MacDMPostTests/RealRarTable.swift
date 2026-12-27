/// What comes out of a valid archive.
struct RealRar: Sendable {
    enum Item: Sendable, Equatable {
        case file(_ path: String, _ size: Int64, _ sha256: String)
        case folder(_ path: String)
        case link(_ path: String, _ target: String)
    }

    /// The archive, or its first volume.
    var name: String
    var items: [Item]

    init(_ name: String, _ items: [Item]) {
        self.name = name
        self.items = items
    }

    /// Printed by `Tools/rartable/rartable.py swift`, which compared every file with the size and the
    /// CRC32 or BLAKE2sp in the archive's headers.
    static let valid: [RealRar] = [
    RealRar("rar.rar", [
        .file("test.txt", 20, "5a5f16e01faf8adf92eb4499a2d3e93010c4b41dbb7f698f4a8466d9f58e6dd2"),
        .folder("testdir"),
        .file("testdir/test.txt", 20, "5a5f16e01faf8adf92eb4499a2d3e93010c4b41dbb7f698f4a8466d9f58e6dd2"),
        .folder("testemptydir"),
        .link("testlink", "test.txt"),
    ]),
    RealRar("rar5_arm.rar", [
        .file("elf-Linux-ARMv7-ls", 90808, "e68c62b49184ed764f324fb4722481d60e1bf321b722238d95247f391960605c"),
    ]),
    RealRar("rar5_blake2.rar", [
        .file("cebula.txt", 814, "1e98540238b2b13d1a22f4f4fa8e2eb6c66e24d46115ffdfafd3f3f981b212e7"),
    ]),
    RealRar("rar5_compressed.rar", [
        .file("test.bin", 1200, "588870a2dade35c2650fbb7898c9a9c7f21fce7c281198604e8d0c9737f2c375"),
    ]),
    RealRar("rar5_fileattr.rar", [
        .folder("dir_hidden"),
        .folder("dir_readonly"),
        .folder("dir_rohidden"),
        .folder("dir_system"),
        .file("hidden.txt", 11, "584a84848d6ae5412ff2b65fdf339da7a2f55b7d0fcddf8469a2bca27c030252"),
        .file("readonly.txt", 11, "6122e0000f6b1f252db8481f26f336503e4e9e6e9206d2449ff703de08465d92"),
        .file("ro_hidden.txt", 11, "eb03adb08b732ed996e9062acf6ed5b3e4b0177a60f49eddf3c8bd6d45b7ff96"),
        .file("system.txt", 11, "6291dc33445cfe4b80f5d4903929d264291a82ad14b515ea04108a6d90e61300"),
    ]),
    RealRar("rar5_hardlink.rar", [
        .file("file.txt", 5, "a883dafc480d466ee04e0d6da986bd78eb1fdd2178d04693723da3a8f95d42f4"),
        .file("hardlink.txt", 5, "a883dafc480d466ee04e0d6da986bd78eb1fdd2178d04693723da3a8f95d42f4"),
    ]),
    RealRar("rar5_multiarchive.part01.rar", [
        .folder("home"),
        .folder("home/antek"),
        .folder("home/antek/temp"),
        .folder("home/antek/temp/build"),
        .folder("home/antek/temp/build/unrar5"),
        .folder("home/antek/temp/build/unrar5/libarchive"),
        .folder("home/antek/temp/build/unrar5/libarchive/bin"),
        .file("home/antek/temp/build/unrar5/libarchive/bin/bsdcat_test", 144608, "b858933c12f1b907dac93a9428ae266c9fcb95df5cb88586fcd752a05305e1eb"),
        .file("home/antek/temp/build/unrar5/libarchive/bin/bsdtar_test", 365672, "30e80423a3ed56cfc27d6fd79e3b40c087d42829aecaec01262e3727762bb2eb"),
    ]),
    RealRar("rar5_multiarchive_solid.part01.rar", [
        .file("cebula.txt", 814, "1e98540238b2b13d1a22f4f4fa8e2eb6c66e24d46115ffdfafd3f3f981b212e7"),
        .file("elf-Linux-ARMv7-ls", 90808, "e68c62b49184ed764f324fb4722481d60e1bf321b722238d95247f391960605c"),
        .file("test.bin", 1200, "588870a2dade35c2650fbb7898c9a9c7f21fce7c281198604e8d0c9737f2c375"),
        .file("test1.bin", 4096, "7d89f86f9f69d744ffff3fc043e15bf89fc3ffc134ffcbb31d164a99bb8b67b0"),
        .file("test2.bin", 4096, "f81e6fceeeab366306b23466bf6bb3aac2875e0906dc20a8652be0696ceb15a2"),
        .file("test3.bin", 4096, "5e621f2b6ce8fed758c3df8221f994eda55d1e432c7cc4349c34a30ec2e1c43d"),
        .file("test4.bin", 4096, "2627f40180217252956edb9a426e8d3e344adaf89019d3bccbe04f6c3416dcdd"),
        .file("test5.bin", 4096, "b0622b648b174abd9c5f3965155bbcc82c642f997ab8949add0a8632bf94e636"),
        .file("test6.bin", 4096, "0b79ce23670b7c2e5a0d4b62f0de7b0c745522be9ed6a9ec70da6991c2f010f2"),
    ]),
    RealRar("rar5_multiple_files.rar", [
        .file("test1.bin", 4096, "7d89f86f9f69d744ffff3fc043e15bf89fc3ffc134ffcbb31d164a99bb8b67b0"),
        .file("test2.bin", 4096, "f81e6fceeeab366306b23466bf6bb3aac2875e0906dc20a8652be0696ceb15a2"),
        .file("test3.bin", 4096, "5e621f2b6ce8fed758c3df8221f994eda55d1e432c7cc4349c34a30ec2e1c43d"),
        .file("test4.bin", 4096, "2627f40180217252956edb9a426e8d3e344adaf89019d3bccbe04f6c3416dcdd"),
    ]),
    RealRar("rar5_multiple_files_solid.rar", [
        .file("test1.bin", 4096, "7d89f86f9f69d744ffff3fc043e15bf89fc3ffc134ffcbb31d164a99bb8b67b0"),
        .file("test2.bin", 4096, "f81e6fceeeab366306b23466bf6bb3aac2875e0906dc20a8652be0696ceb15a2"),
        .file("test3.bin", 4096, "5e621f2b6ce8fed758c3df8221f994eda55d1e432c7cc4349c34a30ec2e1c43d"),
        .file("test4.bin", 4096, "2627f40180217252956edb9a426e8d3e344adaf89019d3bccbe04f6c3416dcdd"),
    ]),
    RealRar("rar5_owner.rar", [
        .file("nobody.txt", 5, "5b503791b99ba19bba0a35fb9e1ba735a4ce20bd59b9bf3e1b624722d3fb4f9d"),
        .file("numeric.txt", 5, "c41c64ef407bf222968822b03205813b0d987ae05c06b7c1a765957ed5e02661"),
        .file("root.txt", 5, "a883dafc480d466ee04e0d6da986bd78eb1fdd2178d04693723da3a8f95d42f4"),
    ]),
    RealRar("rar5_solid.rar", [
        .file("test.bin", 1200, "588870a2dade35c2650fbb7898c9a9c7f21fce7c281198604e8d0c9737f2c375"),
        .file("test1.bin", 4096, "7d89f86f9f69d744ffff3fc043e15bf89fc3ffc134ffcbb31d164a99bb8b67b0"),
        .file("test2.bin", 4096, "f81e6fceeeab366306b23466bf6bb3aac2875e0906dc20a8652be0696ceb15a2"),
        .file("test3.bin", 4096, "5e621f2b6ce8fed758c3df8221f994eda55d1e432c7cc4349c34a30ec2e1c43d"),
        .file("test4.bin", 4096, "2627f40180217252956edb9a426e8d3e344adaf89019d3bccbe04f6c3416dcdd"),
        .file("test5.bin", 4096, "b0622b648b174abd9c5f3965155bbcc82c642f997ab8949add0a8632bf94e636"),
        .file("test6.bin", 4096, "0b79ce23670b7c2e5a0d4b62f0de7b0c745522be9ed6a9ec70da6991c2f010f2"),
    ]),
    RealRar("rar5_stored.rar", [
        .file("helloworld.txt", 29, "fef9ad8cf601b43f76c6320075f62267c6e5c0a526d750a70b80c919a4a0aad8"),
    ]),
    RealRar("rar5_stored_manyfiles.rar", [
        .file("cebula.txt", 814, "1e98540238b2b13d1a22f4f4fa8e2eb6c66e24d46115ffdfafd3f3f981b212e7"),
        .file("make_uue.tcl", 405, "41f7ec23f892c8d4f18f72b01c8748572514475a902d818b92af048c3cb87422"),
        .file("test.bin", 1200, "588870a2dade35c2650fbb7898c9a9c7f21fce7c281198604e8d0c9737f2c375"),
    ]),
    RealRar("rar5_symlink.rar", [
        .folder("dir"),
        .link("dirlink", "dir"),
        .file("file.txt", 5, "a883dafc480d466ee04e0d6da986bd78eb1fdd2178d04693723da3a8f95d42f4"),
        .link("symlink.txt", "file.txt"),
    ]),
    RealRar("rar5_unicode.rar", [
        .file("Ⓗⓐⓡⓓ Ⓛⓘⓝⓚ.txt", 13, "315f5bdb76d078c43b8ac0064e4a0164612b1fce77c869345bfc94c75894edd3"),
        .link("𝒮𝓎𝓂𝒷𝑜𝓁𝒾𝒸 𝐿𝒾𝓃𝓀.txt", "👋🌎.txt"),
        .file("👋🌎.txt", 13, "315f5bdb76d078c43b8ac0064e4a0164612b1fce77c869345bfc94c75894edd3"),
    ]),
    RealRar("rar5_win32.rar", [
        .file("test.bin", 1200, "588870a2dade35c2650fbb7898c9a9c7f21fce7c281198604e8d0c9737f2c375"),
        .file("test1.bin", 4096, "7d89f86f9f69d744ffff3fc043e15bf89fc3ffc134ffcbb31d164a99bb8b67b0"),
        .file("test2.bin", 4096, "f81e6fceeeab366306b23466bf6bb3aac2875e0906dc20a8652be0696ceb15a2"),
        .file("test3.bin", 4096, "5e621f2b6ce8fed758c3df8221f994eda55d1e432c7cc4349c34a30ec2e1c43d"),
        .file("test4.bin", 4096, "2627f40180217252956edb9a426e8d3e344adaf89019d3bccbe04f6c3416dcdd"),
        .file("test5.bin", 4096, "b0622b648b174abd9c5f3965155bbcc82c642f997ab8949add0a8632bf94e636"),
        .file("test6.bin", 4096, "0b79ce23670b7c2e5a0d4b62f0de7b0c745522be9ed6a9ec70da6991c2f010f2"),
        .folder("testdir"),
    ]),
    RealRar("rar5_zip_in_rar.rar", [
        .folder("payload"),
        .file("payload/inner.zip", 165, "98bc6fa21849be095380e778f92677d81a04dca604ba38ae1d7393dae0fb8b17"),
        .file("payload/real_after.txt", 21, "c70b2aeb60e6e3759a38ce3f2c8b2fb36e522d040b94967f4aa51cb5d96327b1"),
    ]),
    RealRar("rar_binary_data.rar", [
        .file("LibarchiveAddingTest.odt", 32618, "98ac49056753603b742f6b44687cad88d45221386530ffa645df410e06f727c2"),
        .file("random_data.bin", 1048576, "345e8b8e0c8a0f050ecd1d65557b291e7247b472f2b0995503df64f5915c68a4"),
    ]),
    RealRar("rar_compress_best.rar", [
        .file("LibarchiveAddingTest.html", 20111, "ee16390e87152d7dec632ae2b37566da6135966e46b5166e6f40a1c827fa61ad"),
        .folder("testdir"),
        .file("testdir/LibarchiveAddingTest.html", 20111, "ee16390e87152d7dec632ae2b37566da6135966e46b5166e6f40a1c827fa61ad"),
        .file("testdir/test.txt", 20, "5a5f16e01faf8adf92eb4499a2d3e93010c4b41dbb7f698f4a8466d9f58e6dd2"),
        .folder("testemptydir"),
        .link("testlink", "LibarchiveAddingTest.html"),
    ]),
    RealRar("rar_compress_normal.rar", [
        .file("LibarchiveAddingTest.html", 20111, "ee16390e87152d7dec632ae2b37566da6135966e46b5166e6f40a1c827fa61ad"),
        .folder("testdir"),
        .file("testdir/LibarchiveAddingTest.html", 20111, "ee16390e87152d7dec632ae2b37566da6135966e46b5166e6f40a1c827fa61ad"),
        .file("testdir/test.txt", 20, "5a5f16e01faf8adf92eb4499a2d3e93010c4b41dbb7f698f4a8466d9f58e6dd2"),
        .folder("testemptydir"),
        .link("testlink", "LibarchiveAddingTest.html"),
    ]),
    RealRar("rar_filter.rar", [
        .file("bsdcat.exe", 204288, "a961532b3a196e0b2c0126ad6f35d511c9fdfeadacbe78a1b15dc221251ad9a2"),
    ]),
    RealRar("rar_multi_lzss_blocks.rar", [
        .file("multi_lzss_blocks_test.txt", 20131111, "49a84a381599f749f93beaf486f3d661883d45659d9f46bfde9d34f72644f208"),
    ]),
    RealRar("rar_multivolume.part0001.rar", [
        .file("LibarchiveAddingTest.html", 20111, "ee16390e87152d7dec632ae2b37566da6135966e46b5166e6f40a1c827fa61ad"),
        .file("ppmd_lzss_conversion_test.txt", 241647978, "a0b8a5130c56577e61620f3f51ae29478a4c5251f1ed575cec73455fc9b485ea"),
        .folder("testdir"),
        .file("testdir/LibarchiveAddingTest.html", 20111, "ee16390e87152d7dec632ae2b37566da6135966e46b5166e6f40a1c827fa61ad"),
        .file("testdir/test.txt", 20, "5a5f16e01faf8adf92eb4499a2d3e93010c4b41dbb7f698f4a8466d9f58e6dd2"),
        .folder("testemptydir"),
        .link("testlink", "LibarchiveAddingTest.html"),
    ]),
    RealRar("rar_noeof.rar", [
        .file("test.txt", 20, "5a5f16e01faf8adf92eb4499a2d3e93010c4b41dbb7f698f4a8466d9f58e6dd2"),
    ]),
    RealRar("rar_ppmd_lzss_conversion.rar", [
        .file("ppmd_lzss_conversion_test.txt", 241647978, "a0b8a5130c56577e61620f3f51ae29478a4c5251f1ed575cec73455fc9b485ea"),
    ]),
    RealRar("rar_subblock.rar", [
        .file("test.txt", 20, "5a5f16e01faf8adf92eb4499a2d3e93010c4b41dbb7f698f4a8466d9f58e6dd2"),
    ]),
    RealRar("rar_unbound_staticdata.rar", [
        .file("poc_b76.txt", 4, "df3f619804a92fdb4057192dc43dd748ea778adc52bc498ce80524c014b81119"),
    ]),
    RealRar("rar_unicode.rar", [
        .file("abcdefghijklmnopqrsテスト.txt", 16, "84674f2bcd7325f909505e1532c6a07fdd33d441168618f5aa24f8346f6bec6e"),
        .folder("表だよ"),
        .link("表だよ/ファイル", "漢字長いファイル名long-filename-in-漢字.txt"),
        .folder("表だよ/新しいフォルダ"),
        .file("表だよ/新しいフォルダ/新規テキスト ドキュメント.txt", 0, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
        .file("表だよ/漢字長いファイル名long-filename-in-漢字.txt", 5, "7faabe854be71defacd1fd3b0403f2c54f446dd60a46db60b7d823cf988a6deb"),
    ]),
    RealRar("rar_windows.rar", [
        .file("test.txt", 16, "2d45c5f87d1b6cef59a1d67a0ddeea9c75a7df81e5b64d30ecff39199b411bd9"),
        .folder("testdir"),
        .file("testdir/test.txt", 16, "2d45c5f87d1b6cef59a1d67a0ddeea9c75a7df81e5b64d30ecff39199b411bd9"),
        .folder("testemptydir"),
        .file("testshortcut.lnk", 441, "08b633f146f22534956b11bbc92e85f3f975e2820ecb892f958db5ae7bd7cf1f"),
    ]),
    ]

    /// Those that bsdtar reads wrongly, from a 7-Zip with RAR support, which checks them itself.
    static let onlyWithSevenZip: [RealRar] = [
        RealRar("rar3_lowdist_reset.rar", [
            .file("lowdist-reset.bin", 64, "353d5f7a0789034186922e5834f666f36fa1f98e18f53fb4140b336ba090a923"),
        ]),
        RealRar("rar5_extra_field_version.rar", [
            .folder("[VER]"),
            .folder("[VER]/1"),
            .folder("[VER]/1/bin"),
            .file("[VER]/1/bin/2to3", 95, "b2672f8304a45f633267966c282924c955f189463ddc728657924d01832a1c0c"),
            .folder("bin"),
            .file("bin/2to3", 95, "b2672f8304a45f633267966c282924c955f189463ddc728657924d01832a1c0c"),
        ]),
        RealRar("rar5_solid_window_shrink.rar", [
            .file("a.txt", 200000, "1e1f86c7b6c707ef8b2eaa70a48b48ad323802fb4b552d661fa8581812ce99cb"),
            .file("b.txt", 797, "4b2d906420909d307c80d6ec8709c54ea310f90bcca5ac49d4d8bdf2a86c0aab"),
        ]),
        RealRar("rar_filter_incomplete_block.rar", [
            .file("f2500.bin", 10000, "0aa5515fef1e70bf15fc5ec629771a9ee6029e49782df8bee9791add8690d020"),
        ]),
    ]

    /// bsdtar gets the content that the CRC asks for; 7-Zip calls the data damaged.
    static let onlyWithBsdtar = ["rar_unbound_staticdata.rar"]

    static let forSevenZip = valid.filter { !onlyWithBsdtar.contains($0.name) } + onlyWithSevenZip
}
