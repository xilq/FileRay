#!/usr/bin/env swift
import Foundation

// Zero-dependency macOS .DS_Store generator for styled DMG installer windows.
// Usage:
//   swift generate_dmg_dsstore.swift <mountPoint> <volumeName> <appName> <bgRelPath>

guard CommandLine.arguments.count == 5 else {
    fputs("Usage: generate_dmg_dsstore.swift <mountPoint> <volumeName> <appName> <bgRelPath>\n", stderr)
    exit(1)
}

let mountPoint = CommandLine.arguments[1]
let volumeName = CommandLine.arguments[2]
let appName    = CommandLine.arguments[3] // e.g. "FileRay.app"
let bgRelPath  = CommandLine.arguments[4] // e.g. ".background/dmg_background.png"

// MARK: - Big-Endian Binary Writer Helpers

extension Data {
    mutating func appendBE(_ value: UInt16) {
        var v = value.bigEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
    mutating func appendBE(_ value: UInt32) {
        var v = value.bigEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
    mutating func appendBE(_ value: Int16) {
        appendBE(UInt16(bitPattern: value))
    }
    mutating func appendASCII(_ s: String) {
        append(s.data(using: .ascii)!)
    }
    mutating func appendPascalString(_ s: String, fixedLength: Int) {
        let bytes = Array(s.utf8.prefix(fixedLength - 1))
        append(UInt8(bytes.count))
        append(contentsOf: bytes)
        let pad = fixedLength - 1 - bytes.count
        if pad > 0 {
            append(contentsOf: [UInt8](repeating: 0, count: pad))
        }
    }
    mutating func appendUTF16BE(_ s: String) {
        for u in s.utf16 {
            appendBE(u)
        }
    }
}

// MARK: - Carbon Alias v2 Record Builder (for icvp backgroundImageAlias)

func macEpochSeconds(_ unixTime: TimeInterval) -> UInt32 {
    // Seconds between 1904-01-01 and 1970-01-01 = 2082844800
    let macTime = unixTime + 2_082_844_800.0
    return macTime > 0 ? UInt32(min(macTime, Double(UInt32.max))) : 0
}

func buildCarbonAlias(mountPoint: String, volumeName: String, bgRelPath: String) -> Data {
    let fullBgPath = (mountPoint as NSString).appendingPathComponent(bgRelPath)
    let parentDirPath = (fullBgPath as NSString).deletingLastPathComponent
    let parentDirName = (parentDirPath as NSString).lastPathComponent
    let fileName = (fullBgPath as NSString).lastPathComponent

    var volStat = stat()
    var dirStat = stat()
    var fileStat = stat()
    stat(mountPoint, &volStat)
    stat(parentDirPath, &dirStat)
    stat(fullBgPath, &fileStat)

    let volCrDate = macEpochSeconds(TimeInterval(volStat.st_birthtimespec.tv_sec))
    let fileCrDate = macEpochSeconds(TimeInterval(fileStat.st_birthtimespec.tv_sec))
    let parentCNID = UInt32(truncatingIfNeeded: dirStat.st_ino)
    let fileCNID   = UInt32(truncatingIfNeeded: fileStat.st_ino)

    var extra = Data()
    func appendTag(_ tag: Int16, payload: Data) {
        extra.appendBE(tag)
        extra.appendBE(UInt16(payload.count))
        extra.append(payload)
        if payload.count % 2 != 0 {
            extra.append(0)
        }
    }

    // Tag 0: Carbon parent folder name
    appendTag(0, payload: Data(parentDirName.utf8))

    // Tag 2: Carbon colon-separated path ("VolumeName:.background:dmg_background.png")
    let carbonPath = "\(volumeName):\(bgRelPath.replacingOccurrences(of: "/", with: ":"))"
    appendTag(2, payload: Data(carbonPath.utf8))

    // Tag 14: Unicode filename (UTF-16BE length + UTF-16BE chars)
    var uFile = Data()
    uFile.appendBE(UInt16(fileName.utf16.count))
    uFile.appendUTF16BE(fileName)
    appendTag(14, payload: uFile)

    // Tag 15: Unicode volume name
    var uVol = Data()
    uVol.appendBE(UInt16(volumeName.utf16.count))
    uVol.appendUTF16BE(volumeName)
    appendTag(15, payload: uVol)

    // Tag 18: POSIX path relative to volume root
    appendTag(18, payload: Data(bgRelPath.utf8))

    // Tag 19: Volume mount point
    appendTag(19, payload: Data(mountPoint.utf8))

    // End tag (-1, length 0)
    extra.appendBE(Int16(-1))
    extra.appendBE(UInt16(0))

    let totalSize = 150 + extra.count
    var alias = Data()
    alias.appendBE(UInt32(0))               // appinfo
    alias.appendBE(UInt16(totalSize))       // recsize
    alias.appendBE(UInt16(2))               // version = 2
    alias.appendBE(UInt16(0))               // kind = file
    alias.appendPascalString(volumeName, fixedLength: 28)
    alias.appendBE(volCrDate)               // volume creation date
    alias.appendASCII("H+")                 // volume signature (HFS+)
    alias.appendBE(UInt16(5))               // volume type (ejectable/dmg)
    alias.appendBE(parentCNID)              // parent directory CNID
    alias.appendPascalString(fileName, fixedLength: 64)
    alias.appendBE(fileCNID)                // file CNID
    alias.appendBE(fileCrDate)              // file creation date
    alias.appendBE(UInt32(0))               // file type
    alias.appendBE(UInt32(0))               // file creator
    alias.appendBE(Int16(-1))               // nlvl_from
    alias.appendBE(Int16(-1))               // nlvl_to
    alias.appendBE(UInt32(0x00000D02))      // volume attributes
    alias.appendBE(UInt16(0))               // volume fsid
    alias.append(contentsOf: [UInt8](repeating: 0, count: 10)) // reserved
    assert(alias.count == 150)
    alias.append(extra)
    return alias
}

// MARK: - .DS_Store Record Encoding

struct DSRecord {
    let filename: String
    let code: String     // 4-char FourCC
    let type: String     // "blob", "type", "long", etc.
    let value: Data

    func encode() -> Data {
        var d = Data()
        d.appendBE(UInt32(filename.utf16.count))
        d.appendUTF16BE(filename)
        d.appendASCII(code)
        d.appendASCII(type)
        if type == "blob" {
            d.appendBE(UInt32(value.count))
        }
        d.append(value)
        return d
    }
}

func makeBinaryPlist(_ dict: [String: Any]) -> Data {
    return try! PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
}

func makeIlocBlob(x: UInt32, y: UInt32) -> Data {
    var d = Data()
    d.appendBE(x)
    d.appendBE(y)
    d.appendBE(UInt32(0xFFFFFFFF))
    d.appendBE(UInt32(0xFFFF0000))
    return d
}

// Build Finder window & icon view records
let fullBgPath = (mountPoint as NSString).appendingPathComponent(bgRelPath)
let bgURL = URL(fileURLWithPath: fullBgPath)
let bgBookmark = try! bgURL.bookmarkData(
    options: [],
    includingResourceValuesForKeys: nil,
    relativeTo: nil
)
let bgAlias = buildCarbonAlias(mountPoint: mountPoint, volumeName: volumeName, bgRelPath: bgRelPath)

let bwspPlist = makeBinaryPlist([
    "ContainerShowSidebar": false,
    "ShowPathbar": false,
    "ShowSidebar": false,
    "ShowStatusBar": false,
    "ShowTabView": false,
    "ShowToolbar": false,
    "WindowBounds": "{{200, 140}, {600, 428}}",
])

let icvpPlist = makeBinaryPlist([
    "arrangeBy": "none",
    "backgroundColorBlue": 1.0,
    "backgroundColorGreen": 1.0,
    "backgroundColorRed": 1.0,
    "backgroundImageAlias": bgAlias,
    "backgroundType": 2,
    "gridOffsetX": 0.0,
    "gridOffsetY": 0.0,
    "gridSpacing": 100.0,
    "iconSize": 112.0,
    "labelOnBottom": true,
    "scrollPositionX": 0.0,
    "scrollPositionY": 0.0,
    "showIconPreview": true,
    "showItemInfo": false,
    "textSize": 13.0,
    "viewOptionsVersion": 1,
])

var vSrnVal = Data()
vSrnVal.appendBE(UInt32(1))

var records: [DSRecord] = [
    DSRecord(filename: ".", code: "bwsp", type: "blob", value: bwspPlist),
    DSRecord(filename: ".", code: "icvp", type: "blob", value: icvpPlist),
    DSRecord(filename: ".", code: "pBBk", type: "blob", value: bgBookmark),
    DSRecord(filename: ".", code: "vSrn", type: "long", value: vSrnVal),
    DSRecord(filename: ".", code: "vstl", type: "type", value: Data("icnv".utf8)),
    DSRecord(filename: "Applications", code: "Iloc", type: "blob", value: makeIlocBlob(x: 435, y: 190)),
    DSRecord(filename: appName, code: "Iloc", type: "blob", value: makeIlocBlob(x: 165, y: 190)),
]

// .DS_Store B-tree requires records sorted by case-insensitive filename, then FourCC code
records.sort { a, b in
    let cmp = a.filename.lowercased().compare(b.filename.lowercased(), options: .literal)
    if cmp != .orderedSame { return cmp == .orderedAscending }
    return a.code < b.code
}

// MARK: - Buddy Allocator & Single-Leaf B-Tree Serializer

// Block layout (offsets inside Buddy address space, i.e., file offset - 4):
//   Block 0 (Allocator root): offset 0x2000 (8192), size 2048 (log2 = 11)
//   Block 1 (DSDB header):    offset 0x0040 (64),   size 32   (log2 = 5)
//   Block 2 (B-tree leaf):    offset 0x1000 (4096), size 4096 (log2 = 12)
// Total Buddy file payload = 0x2800 (10240) bytes + 4-byte alignment prefix = 10244 bytes.

func packBlockAddr(offset: UInt32, sizeLog2: UInt32) -> UInt32 {
    return (offset & ~0x1F) | (sizeLog2 & 0x1F)
}

let block0Addr = packBlockAddr(offset: 0x2000, sizeLog2: 11) // 2048 bytes
let block1Addr = packBlockAddr(offset: 0x0040, sizeLog2: 5)  // 32 bytes
let block2Addr = packBlockAddr(offset: 0x1000, sizeLog2: 12) // 4096 bytes

// 1. Build Block 1: DSDB Superblock (20 bytes used inside 32-byte block)
var dsdb = Data()
dsdb.appendBE(UInt32(2))              // rootNode = block 2
dsdb.appendBE(UInt32(0))              // levels = 0 (root is leaf)
dsdb.appendBE(UInt32(records.count))  // record count
dsdb.appendBE(UInt32(1))              // node count = 1
dsdb.appendBE(UInt32(0x1000))         // page size = 4096

// 2. Build Block 2: B-tree Leaf Node (4096 bytes)
var leaf = Data()
leaf.appendBE(UInt32(0))              // P = 0 (leaf node)
leaf.appendBE(UInt32(records.count))  // count
for rec in records {
    leaf.append(rec.encode())
}
guard leaf.count <= 4096 else {
    fputs("Error: B-tree leaf overflow (\(leaf.count) > 4096)\n", stderr)
    exit(1)
}

// 3. Build Block 0: Allocator Root Block (2048 bytes)
var allocRoot = Data()
allocRoot.appendBE(UInt32(3))         // numOffsets = 3 (blocks 0, 1, 2)
allocRoot.appendBE(UInt32(0))         // unknown = 0
allocRoot.appendBE(block0Addr)
allocRoot.appendBE(block1Addr)
allocRoot.appendBE(block2Addr)
// Pad offset table to 256 entries
for _ in 3..<256 {
    allocRoot.appendBE(UInt32(0))
}
// TOC: 1 entry mapping "DSDB" -> block 1
allocRoot.appendBE(UInt32(1))
allocRoot.append(UInt8(4))
allocRoot.appendASCII("DSDB")
allocRoot.appendBE(UInt32(1))
// Valid Buddy Allocator free lists matching allocated blocks (0x0040/32, 0x1000/4096, 0x2000/2048)
let freeLists: [Int: [UInt32]] = [
    5:  [0x0020, 0x0060],
    7:  [0x0080],
    8:  [0x0100],
    9:  [0x0200],
    10: [0x0400],
    11: [0x0800, 0x2800],
    12: [0x3000],
    14: [0x4000],
    15: [0x8000],
    16: [0x10000],
    17: [0x20000],
    18: [0x40000],
    19: [0x80000],
    20: [0x100000],
    21: [0x200000],
    22: [0x400000],
    23: [0x800000],
    24: [0x1000000],
    25: [0x2000000],
    26: [0x4000000],
    27: [0x8000000],
    28: [0x10000000],
    29: [0x20000000],
    30: [0x40000000],
]
for k in 0..<32 {
    let entries = freeLists[k] ?? []
    allocRoot.appendBE(UInt32(entries.count))
    for addr in entries {
        allocRoot.appendBE(addr)
    }
}

// 4. Assemble full .DS_Store buffer
var fileBuf = Data(repeating: 0, count: 4 + 0x2800)

// File prefix (4 bytes) + Bud1 Header (32 bytes)
var hdr = Data()
hdr.appendBE(UInt32(0x00000001))      // alignment int = 1
hdr.appendASCII("Bud1")               // magic
hdr.appendBE(UInt32(0x2000))          // root block offset
hdr.appendBE(UInt32(0x0800))          // root block size (2048)
hdr.appendBE(UInt32(0x2000))          // root block offset copy
hdr.append(contentsOf: [UInt8](repeating: 0, count: 16))

fileBuf.replaceSubrange(0..<hdr.count, with: hdr)
fileBuf.replaceSubrange((4 + 0x0040)..<(4 + 0x0040 + dsdb.count), with: dsdb)
fileBuf.replaceSubrange((4 + 0x1000)..<(4 + 0x1000 + leaf.count), with: leaf)
fileBuf.replaceSubrange((4 + 0x2000)..<(4 + 0x2000 + allocRoot.count), with: allocRoot)

let outPath = (mountPoint as NSString).appendingPathComponent(".DS_Store")
try! fileBuf.write(to: URL(fileURLWithPath: outPath))
print("Generated styled .DS_Store at \(outPath) (\(fileBuf.count) bytes, \(records.count) records)")
