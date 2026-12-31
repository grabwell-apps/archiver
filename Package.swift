// swift-tools-version:5.10
import PackageDescription

// Third-party code lives in Vendor/, one folder per library with its licence; see THIRD-PARTY-NOTICES.md.
// All of it is compiled into the app (permissive licences only). Warnings in vendored code are silenced (-w):
// it is upstream code we don't change.
let vendorC: [CSetting] = [.unsafeFlags(["-w", "-UDEBUG"])]

let package = Package(
    name: "GrabwellArchiver",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "MacApp", targets: ["MacApp"]),
        .executable(name: "ArchiverCLI", targets: ["ArchiverCLI"]),
        // D2: RAR support from RARLAB's unRAR, as its own library (unRAR licence, not MIT). The app loads it at run
        // time and works without it; "Free software only" turns it off.
        .library(name: "unrar", type: .dynamic, targets: ["CUnRAR"]),
        // G-A8.31: the Spotlight importer plug-in; build-app.sh wraps it in Contents/Library/Spotlight/*.mdimporter.
        .library(name: "SpotlightImporter", type: .dynamic, targets: ["SpotlightImporter"]),
    ],
    targets: [
        // xz / liblzma 5.8.5 (0BSD): .xz, .lzma and 7z LZMA/LZMA2 for libarchive.
        .target(name: "CLZMA", path: "Vendor/xz", exclude: ["COPYING", "COPYING.0BSD", "AUTHORS"],
                sources: ["src"], publicHeadersPath: "src/liblzma/api",
                cSettings: vendorC + [.define("HAVE_CONFIG_H"), .define("TUKLIB_SYMBOL_PREFIX", to: "lzma_"),
                    .headerSearchPath("."), .headerSearchPath("src/common"),
                    .headerSearchPath("src/liblzma/common"), .headerSearchPath("src/liblzma/check"),
                    .headerSearchPath("src/liblzma/lz"), .headerSearchPath("src/liblzma/lzma"),
                    .headerSearchPath("src/liblzma/rangecoder"), .headerSearchPath("src/liblzma/delta"),
                    .headerSearchPath("src/liblzma/simple")]),
        // Zstandard 1.6.0 (BSD-3, chosen from its BSD/GPLv2 dual licence).
        .target(name: "CZstd", path: "Vendor/zstd", exclude: ["LICENSE", "COPYING"],
                sources: ["common", "compress", "decompress"], publicHeadersPath: "include",
                cSettings: vendorC + [.define("ZSTD_DISABLE_ASM"), .define("ZSTD_MULTITHREAD"),
                    .define("XXH_NAMESPACE", to: "ZSTD_"), .headerSearchPath("common")]),
        // LZ4 1.11.1 library (BSD-2): opening .lz4.
        .target(name: "CLZ4", path: "Vendor/lz4", exclude: ["LICENSE"],
                sources: ["lz4.c", "lz4hc.c", "lz4frame.c", "xxhash.c"], publicHeadersPath: "include",
                cSettings: vendorC + [.headerSearchPath("include"), .define("XXH_NAMESPACE", to: "LZ4_")]),
        // libarchive 3.8.12 (BSD-2 with the exceptions listed in its COPYING): tar.*, ZIP, 7z, ISO, cab, xar, cpio,
        // lzh, RAR reading. Links macOS's own zlib, bzip2, iconv and expat; crypto from CommonCrypto.
        .target(name: "CLibArchive", dependencies: ["CLZMA", "CZstd", "CLZ4"], path: "Vendor/libarchive",
                exclude: ["COPYING", "config.h"], sources: ["src"], publicHeadersPath: "include",
                cSettings: vendorC + [.define("HAVE_CONFIG_H"), .headerSearchPath("."), .headerSearchPath("include")],
                linkerSettings: [.linkedLibrary("z"), .linkedLibrary("bz2"), .linkedLibrary("iconv"),
                                 .linkedLibrary("expat")]),
        // LZMA SDK 26.07 (public domain, from the SDK package, not 7-Zip's LGPL sources): the 7z handler with 7zAES
        // encryption, LZMA/LZMA2/PPMd/BCJ codecs. Compiled unchanged with no extra macros (CSevenZip relies on that).
        .target(name: "LZMASDK", path: "Vendor/lzma-sdk", exclude: ["DOC"], sources: ["C", "CPP"],
                publicHeadersPath: "include", cSettings: vendorC, cxxSettings: [.unsafeFlags(["-w", "-UDEBUG"])]),
        // Our C interface over the SDK's 7z handler: encrypted and split 7z archives, in-place 7z updates.
        .target(name: "CSevenZip", dependencies: ["LZMASDK"], cxxSettings: [.unsafeFlags(["-Wno-deprecated-declarations"])]),
        // Our interface to the unRAR library: a header only (MIT); ArchiverCore finds the functions with dlsym.
        .target(name: "CUnRARShim"),
        // unRAR 7.30 (unrarsrc-7.3.3, unRAR licence: extraction only, never a RAR-compatible archiver): the library
        // build of its makefile (OBJECTS + LIB_OBJ), plus recvol/rs for rebuilding parts from .rev files, and our
        // glue in grabwell/. Sources unchanged.
        .target(name: "CUnRAR", dependencies: ["CUnRARShim"], path: "Vendor/unrar",
                sources: ["rar.cpp", "strlist.cpp", "strfn.cpp", "pathfn.cpp", "smallfn.cpp", "global.cpp", "file.cpp",
                          "filefn.cpp", "filcreat.cpp", "archive.cpp", "arcread.cpp", "unicode.cpp", "system.cpp",
                          "crypt.cpp", "crc.cpp", "rawread.cpp", "encname.cpp", "resource.cpp", "match.cpp", "timefn.cpp",
                          "rdwrfn.cpp", "consio.cpp", "options.cpp", "errhnd.cpp", "rarvm.cpp", "secpassword.cpp",
                          "rijndael.cpp", "getbits.cpp", "sha1.cpp", "sha256.cpp", "blake2s.cpp", "hash.cpp", "extinfo.cpp",
                          "extract.cpp", "volume.cpp", "list.cpp", "find.cpp", "unpack.cpp", "headers.cpp", "threadpool.cpp",
                          "rs16.cpp", "cmddata.cpp", "ui.cpp", "largepage.cpp", "filestr.cpp", "scantree.cpp", "dll.cpp",
                          "qopen.cpp", "recvol.cpp", "rs.cpp", "grabwell/glue.cpp"],
                publicHeadersPath: "grabwell/include",
                cxxSettings: [.define("RARDLL"), .define("RAR_SMP"), .define("_FILE_OFFSET_BITS", to: "64"),
                              .define("_LARGEFILE_SOURCE"), .unsafeFlags(["-w", "-UDEBUG"])]),
        // Everything testable without a screen: formats, reading, extracting with the safety rules, creating,
        // testing, settings, messages. liblzma and zstd directly too, for the benchmark.
        .target(name: "ArchiverCore", dependencies: ["CLibArchive", "CSevenZip", "CLZMA", "CZstd", "CUnRARShim", "ArchiverShared"]),
        // Plain Swift shared with the Finder extension: the menu the app describes and the hand-off back.
        .target(name: "ArchiverShared"),
        // The tests link unRAR in (the app loads it at run time) and carry sample RAR files from libarchive's tests.
        .testTarget(name: "ArchiverCoreTests", dependencies: ["ArchiverCore", "CUnRAR"], resources: [.copy("Fixtures")]),
        .testTarget(name: "SpotlightImporterTests", dependencies: ["SpotlightImporter", "CSpotlightImporter", "ArchiverCore"]),
        // The Mac app.
        .executableTarget(name: "MacApp", dependencies: ["ArchiverCore"]),
        // The command-line tool (M10, G-A11.31): build-app.sh puts it in Contents/MacOS under CLI_NAME.
        .executableTarget(name: "ArchiverCLI", dependencies: ["ArchiverCore"]),
        // App extensions (M9): plain executables that start in _NSExtensionMain; scripts/build-app.sh wraps each in
        // an .appex with its Info.plist and sandbox entitlements.
        .executableTarget(name: "QuickLookExtension", dependencies: ["ArchiverCore"],
                          linkerSettings: [.linkedFramework("Quartz"), .unsafeFlags(["-Xlinker", "-e", "-Xlinker", "_NSExtensionMain"])]),
        // Spotlight (G-A8.31): an importer plug-in, not an app extension (Spotlight import extensions don't run on
        // macOS). The C part is the plug-in interface Spotlight calls; the Swift part reads the names.
        .target(name: "CSpotlightImporter", linkerSettings: [.linkedFramework("CoreServices")]),
        .target(name: "SpotlightImporter", dependencies: ["ArchiverCore", "CSpotlightImporter"]),
        .executableTarget(name: "ShareExtension", dependencies: ["ArchiverShared"],
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-e", "-Xlinker", "_NSExtensionMain"])]),
        .executableTarget(name: "FinderExtension", dependencies: ["ArchiverShared"],
                          linkerSettings: [.linkedFramework("FinderSync"), .unsafeFlags(["-Xlinker", "-e", "-Xlinker", "_NSExtensionMain"])]),
    ],
    cxxLanguageStandard: .cxx17
)
