import AVFoundation
import CryptoKit
import Foundation
import PDFKit
import UIKit
import UniformTypeIdentifiers

// MARK: - Notability `.ntb` UTType

extension UTType {
    /// Notability modern cloud note package (`.ntb`, PKZIP + FlatBuffers `noteBundle`).
    static let notabilityNTB: UTType = UTType(importedAs: "com.gingerlabs.ntb", conformingTo: .zip)
}

// MARK: - FlatBuffers Low-Level Reader (Bounds-Checked, Schema-less)

private struct NTBFlatBufferReader {
    let data: Data
    let count: Int

    init(_ data: Data) {
        self.data = data
        self.count = data.count
    }

    func u8(_ offset: Int) -> UInt8? {
        guard offset >= 0, offset < count else { return nil }
        return data[offset]
    }

    func i8(_ offset: Int) -> Int8? {
        u8(offset).map { Int8(bitPattern: $0) }
    }

    func u16(_ offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= count else { return nil }
        return UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    func u32(_ offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= count else { return nil }
        return UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    func i32(_ offset: Int) -> Int32? {
        u32(offset).map { Int32(bitPattern: $0) }
    }

    func u64(_ offset: Int) -> UInt64? {
        guard let lo = u32(offset), let hi = u32(offset + 4) else { return nil }
        return UInt64(lo) | (UInt64(hi) << 32)
    }

    func f32(_ offset: Int) -> Float? {
        u32(offset).map { Float(bitPattern: $0) }
    }

    func bytes(_ offset: Int, length: Int) -> Data? {
        guard offset >= 0, length >= 0, offset + length <= count else { return nil }
        return data.subdata(in: offset..<(offset + length))
    }

    var rootTable: Int? {
        u32(0).map { Int($0) }
    }

    /// Returns field byte offsets for table at `tablePos`. Absent fields are `0`.
    func vtableFields(at tablePos: Int) -> [Int]? {
        guard let soff = i32(tablePos) else { return nil }
        let vp = tablePos - Int(soff)
        guard vp >= 0, let vsize = u16(vp) else { return nil }
        let vlen = Int(vsize)
        guard vlen >= 4, vp + vlen <= count else { return nil }
        let n = (vlen - 4) / 2
        var fields = [Int]()
        fields.reserveCapacity(n)
        for i in 0..<n {
            guard let fo = u16(vp + 4 + i * 2) else { return nil }
            fields.append(Int(fo))
        }
        return fields
    }

    func fieldPos(_ tablePos: Int, _ fields: [Int], _ slot: Int) -> Int? {
        guard slot >= 0, slot < fields.count else { return nil }
        let off = fields[slot]
        guard off > 0 else { return nil }
        let pos = tablePos + off
        guard pos >= 0, pos < count else { return nil }
        return pos
    }

    func fieldPos(_ tablePos: Int, slot: Int) -> Int? {
        guard let fields = vtableFields(at: tablePos) else { return nil }
        return fieldPos(tablePos, fields, slot)
    }

    func follow(_ pos: Int) -> Int? {
        guard let rel = i32(pos) else { return nil }
        let target = pos + Int(rel)
        guard target >= 0, target < count else { return nil }
        return target
    }

    func offsetField(_ tablePos: Int, _ fields: [Int], _ slot: Int) -> Int? {
        guard let pos = fieldPos(tablePos, fields, slot) else { return nil }
        return follow(pos)
    }

    func stringField(_ tablePos: Int, _ fields: [Int], _ slot: Int) -> String? {
        guard let target = offsetField(tablePos, fields, slot),
              let len = u32(target),
              let raw = bytes(target + 4, length: Int(len)) else { return nil }
        return String(data: raw, encoding: .utf8)
    }

    func byteVector(_ tablePos: Int, _ fields: [Int], _ slot: Int) -> Data? {
        guard let target = offsetField(tablePos, fields, slot),
              let len = u32(target) else { return nil }
        return bytes(target + 4, length: Int(len))
    }

    func tableVector(_ tablePos: Int, _ fields: [Int], _ slot: Int) -> [Int] {
        guard let vecPos = offsetField(tablePos, fields, slot),
              let len = u32(vecPos) else { return [] }
        let n = Int(len)
        guard n >= 0, vecPos + 4 + n * 4 <= count else { return [] }
        var out = [Int]()
        out.reserveCapacity(min(n, 4096))
        for i in 0..<n {
            if let t = follow(vecPos + 4 + i * 4) {
                out.append(t)
            }
        }
        return out
    }

    func pointVector(_ tablePos: Int, _ fields: [Int], _ slot: Int) -> [CGPoint]? {
        guard let vecPos = offsetField(tablePos, fields, slot),
              let len = u32(vecPos) else { return nil }
        let n = Int(len)
        guard n >= 0, vecPos + 4 + n * 8 <= count else { return nil }
        var pts = [CGPoint]()
        pts.reserveCapacity(n)
        for i in 0..<n {
            let p = vecPos + 4 + i * 8
            guard let x = f32(p), let y = f32(p + 4), x.isFinite, y.isFinite else { return nil }
            pts.append(CGPoint(x: CGFloat(x), y: CGFloat(y)))
        }
        return pts
    }

    func pairField(_ tablePos: Int, _ fields: [Int], _ slot: Int) -> CGPoint? {
        guard let pos = fieldPos(tablePos, fields, slot),
              let x = f32(pos), let y = f32(pos + 4),
              x.isFinite, y.isFinite else { return nil }
        return CGPoint(x: CGFloat(x), y: CGFloat(y))
    }

    func rgbaField(_ tablePos: Int, _ fields: [Int], _ slot: Int) -> (UInt8, UInt8, UInt8, UInt8)? {
        guard let pos = fieldPos(tablePos, fields, slot),
              let r = u8(pos), let g = u8(pos + 1), let b = u8(pos + 2), let a = u8(pos + 3) else { return nil }
        return (r, g, b, a)
    }

    func entityID(_ tablePos: Int, _ fields: [Int], _ slot: Int) -> NTBEntityID? {
        guard let pos = fieldPos(tablePos, fields, slot),
              let site = u16(pos), let ts = u32(pos + 4) else { return nil }
        return NTBEntityID(site: site, seq: ts)
    }

    func seqID(_ tablePos: Int, _ fields: [Int], _ slot: Int) -> NTBSeqID? {
        guard let pos = fieldPos(tablePos, fields, slot),
              let site = u16(pos), let ts = u32(pos + 4), let idx = u32(pos + 8) else { return nil }
        return NTBSeqID(site: site, seq: ts, index: idx)
    }

    func entityIDVector(_ tablePos: Int, _ fields: [Int], _ slot: Int) -> [NTBEntityID] {
        guard let vecPos = offsetField(tablePos, fields, slot),
              let len = u32(vecPos) else { return [] }
        let n = Int(len)
        guard n >= 0, vecPos + 4 + n * 8 <= count else { return [] }
        var out = [NTBEntityID]()
        out.reserveCapacity(n)
        for i in 0..<n {
            let p = vecPos + 4 + i * 8
            if let site = u16(p), let ts = u32(p + 4) {
                out.append(NTBEntityID(site: site, seq: ts))
            }
        }
        return out
    }

    func seqIDVector(_ tablePos: Int, _ fields: [Int], _ slot: Int) -> [NTBSeqID] {
        guard let vecPos = offsetField(tablePos, fields, slot),
              let len = u32(vecPos) else { return [] }
        let n = Int(len)
        guard n >= 0, vecPos + 4 + n * 12 <= count else { return [] }
        var out = [NTBSeqID]()
        out.reserveCapacity(n)
        for i in 0..<n {
            let p = vecPos + 4 + i * 12
            if let site = u16(p), let ts = u32(p + 4), let idx = u32(p + 8) {
                out.append(NTBSeqID(site: site, seq: ts, index: idx))
            }
        }
        return out
    }

    func nestedBool(_ tablePos: Int, _ fields: [Int], outer: Int, inner: Int) -> Bool? {
        guard let sub = offsetField(tablePos, fields, outer),
              let sf = vtableFields(at: sub) else { return nil }
        guard let pos = fieldPos(sub, sf, inner), let v = u8(pos) else { return false }
        return v != 0
    }

    func nestedF32(_ tablePos: Int, _ fields: [Int], outer: Int, inner: Int) -> Float? {
        guard let sub = offsetField(tablePos, fields, outer),
              let sf = vtableFields(at: sub),
              let pos = fieldPos(sub, sf, inner) else { return nil }
        return f32(pos)
    }

    func nestedU8(_ tablePos: Int, _ fields: [Int], outer: Int, inner: Int) -> UInt8? {
        guard let sub = offsetField(tablePos, fields, outer),
              let sf = vtableFields(at: sub),
              let pos = fieldPos(sub, sf, inner) else { return nil }
        return u8(pos)
    }

    func nestedString(_ tablePos: Int, _ fields: [Int], outer: Int, inner: Int) -> String? {
        guard let sub = offsetField(tablePos, fields, outer),
              let sf = vtableFields(at: sub) else { return nil }
        return stringField(sub, sf, inner)
    }
}

// MARK: - FlatBuffers Forward-Offset Builder (Native-Verifier Compliant)

private final class NTBFlatBufferBuilder {
    var buf: [UInt8]

    init(reserveRootOffset: Bool = true) {
        self.buf = reserveRootOffset ? [0, 0, 0, 0] : []
    }

    func align(_ n: Int) {
        guard n > 1 else { return }
        let rem = buf.count % n
        if rem != 0 {
            buf.append(contentsOf: repeatElement(UInt8(0), count: n - rem))
        }
    }

    private static func fieldAlign(_ size: Int) -> Int {
        if size % 8 == 0 { return 8 }
        if size % 4 == 0 { return 4 }
        if size % 2 == 0 { return 2 }
        return 1
    }

    func writeTable(_ fields: [(Int, [UInt8])]) -> Int {
        let sorted = fields.sorted { $0.0 < $1.0 }
        var fieldOffs: [(Int, Int)] = []
        fieldOffs.reserveCapacity(sorted.count)
        var dataOff = 4
        var maxAlign = 4
        for (idx, bytes) in sorted {
            let a = Self.fieldAlign(bytes.count)
            if a > maxAlign { maxAlign = a }
            if dataOff % a != 0 { dataOff += a - (dataOff % a) }
            fieldOffs.append((idx, dataOff))
            dataOff += bytes.count
        }
        let tableSize = (dataOff + 1) & ~1
        let nfields = (sorted.last?.0 ?? -1) + 1
        let vtableSize = 4 + max(0, nfields) * 2
        var offMap: [Int: UInt16] = [:]
        for (idx, off) in fieldOffs { offMap[idx] = UInt16(off) }

        // Write vtable BEFORE table (positive soffset, canonical FlatBuffers layout)
        // and guarantee 2-byte VOffset alignment so Swift FlatBuffers Verifier.visitTable
        // never throws FlatbuffersErrors.missAlignedPointer (Error 0).
        align(2)
        let vp = buf.count
        appendU16(UInt16(vtableSize))
        appendU16(UInt16(tableSize))
        for fi in 0..<max(0, nfields) {
            appendU16(offMap[fi] ?? 0)
        }

        align(maxAlign)
        let tp = buf.count
        let soffset = Int32(tp - vp)
        appendU32(UInt32(bitPattern: soffset))

        for (k, (_, bytes)) in sorted.enumerated() {
            let off = fieldOffs[k].1
            while buf.count < tp + off { buf.append(0) }
            buf.append(contentsOf: bytes)
        }
        while buf.count < tp + tableSize { buf.append(0) }
        return tp
    }

    func fieldPos(tablePos: Int, slot: Int) -> Int? {
        guard tablePos + 4 <= buf.count else { return nil }
        let soff = readI32(at: tablePos)
        let vp = tablePos - Int(soff)
        guard vp >= 0, vp + 4 <= buf.count else { return nil }
        let vsize = Int(readU16(at: vp))
        guard 4 + slot * 2 + 2 <= vsize else { return nil }
        let off = Int(readU16(at: vp + 4 + slot * 2))
        return off > 0 ? tablePos + off : nil
    }

    func patchUOffset(tablePos: Int, slot: Int, target: Int) {
        guard let pos = fieldPos(tablePos: tablePos, slot: slot) else { return }
        let rel = UInt32(bitPattern: Int32(target - pos))
        writeU32(rel, at: pos)
    }

    func writeString(_ s: String) -> Int {
        align(4)
        let pos = buf.count
        let utf8 = Array(s.utf8)
        appendU32(UInt32(utf8.count))
        buf.append(contentsOf: utf8)
        buf.append(0) // NUL terminator required by native FlatBuffers verifier
        return pos
    }

    func writeByteVector(_ bytes: [UInt8]) -> Int {
        align(4)
        let pos = buf.count
        appendU32(UInt32(bytes.count))
        buf.append(contentsOf: bytes)
        return pos
    }

    func writeStructVector(_ bytes: [UInt8], elementSize: Int, elementAlign: Int = 4) -> Int {
        let req = max(4, elementAlign)
        let rem = (buf.count + 4) % req
        if rem != 0 {
            buf.append(contentsOf: repeatElement(UInt8(0), count: req - rem))
        }
        let pos = buf.count
        let count = elementSize > 0 ? bytes.count / elementSize : 0
        appendU32(UInt32(count))
        buf.append(contentsOf: bytes)
        return pos
    }

    func writeUOffsetSlots(_ count: Int) -> Int {
        align(4)
        let pos = buf.count
        appendU32(UInt32(count))
        buf.append(contentsOf: repeatElement(UInt8(0), count: count * 4))
        return pos
    }

    func patchUOffsetSlot(vecPos: Int, index: Int, target: Int) {
        let pos = vecPos + 4 + index * 4
        let rel = UInt32(bitPattern: Int32(target - pos))
        writeU32(rel, at: pos)
    }

    func finish(root: Int) -> Data {
        align(8)
        writeU32(UInt32(root), at: 0)
        return Data(buf)
    }

    private func appendU16(_ v: UInt16) {
        buf.append(UInt8(v & 0xFF))
        buf.append(UInt8((v >> 8) & 0xFF))
    }

    private func appendU32(_ v: UInt32) {
        buf.append(UInt8(v & 0xFF))
        buf.append(UInt8((v >> 8) & 0xFF))
        buf.append(UInt8((v >> 16) & 0xFF))
        buf.append(UInt8((v >> 24) & 0xFF))
    }

    private func writeU32(_ v: UInt32, at pos: Int) {
        buf[pos] = UInt8(v & 0xFF)
        buf[pos + 1] = UInt8((v >> 8) & 0xFF)
        buf[pos + 2] = UInt8((v >> 16) & 0xFF)
        buf[pos + 3] = UInt8((v >> 24) & 0xFF)
    }

    private func writeI32(_ v: Int32, at pos: Int) {
        writeU32(UInt32(bitPattern: v), at: pos)
    }

    private func readU16(at pos: Int) -> UInt16 {
        UInt16(buf[pos]) | (UInt16(buf[pos + 1]) << 8)
    }

    private func readI32(at pos: Int) -> Int32 {
        let u = UInt32(buf[pos])
            | (UInt32(buf[pos + 1]) << 8)
            | (UInt32(buf[pos + 2]) << 16)
            | (UInt32(buf[pos + 3]) << 24)
        return Int32(bitPattern: u)
    }
}

// MARK: - NTB Identifiers & Binary Primitives

private struct NTBEntityID: Hashable {
    var site: UInt16
    var seq: UInt32
}

private struct NTBSeqID: Hashable {
    var site: UInt16
    var seq: UInt32
    var index: UInt32
}

private enum NTBEncode {
    static func u16(_ v: UInt16) -> [UInt8] {
        [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]
    }

    static func u32(_ v: UInt32) -> [UInt8] {
        [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
    }

    static func u64(_ v: UInt64) -> [UInt8] {
        u32(UInt32(v & 0xFFFF_FFFF)) + u32(UInt32((v >> 32) & 0xFFFF_FFFF))
    }

    static func f32(_ v: Float) -> [UInt8] {
        u32(v.bitPattern)
    }

    static func sf(_ id: NTBEntityID) -> [UInt8] {
        u16(id.site) + [0, 0] + u32(id.seq)
    }

    static func df(_ id: NTBSeqID) -> [UInt8] {
        u16(id.site) + [0, 0] + u32(id.seq) + u32(id.index)
    }

    static func xy(_ x: Float, _ y: Float) -> [UInt8] {
        f32(x) + f32(y)
    }

    static func boundary(_ loc: NTBSeqID, after: Bool) -> [UInt8] {
        df(loc) + [after ? 1 : 0, 0, 0, 0]
    }

    static func connectorEndpoint(page: NTBSeqID, point: CGPoint) -> [UInt8] {
        df(page) + xy(Float(point.x), Float(point.y))
    }

    static func rgba(_ hex: String, alphaOverride: UInt8? = nil) -> [UInt8] {
        let color = UIColor(hex: hex)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        let rb = UInt8(max(0, min(255, Int((r * 255.0).rounded()))))
        let gb = UInt8(max(0, min(255, Int((g * 255.0).rounded()))))
        let bb = UInt8(max(0, min(255, Int((b * 255.0).rounded()))))
        let ab = alphaOverride ?? UInt8(max(0, min(255, Int((a * 255.0).rounded()))))
        return [rb, gb, bb, ab]
    }

    static func hex(r: UInt8, g: UInt8, b: UInt8) -> String {
        String(format: "#%02X%02X%02X", r, g, b)
    }

    static func f16ToF32(_ value: UInt16) -> Float {
        let sign = UInt32(value & 0x8000) << 16
        let exp = UInt32((value >> 10) & 0x1F)
        let frac = UInt32(value & 0x03FF)
        let bits: UInt32
        if exp == 0 {
            if frac == 0 {
                bits = sign
            } else {
                let shift = UInt32(frac.leadingZeroBitCount - 21)
                let norm = (frac << shift) & 0x03FF
                bits = sign | ((127 - 15 - shift + 1) << 23) | (norm << 13)
            }
        } else if exp == 0x1F {
            bits = sign | 0x7F80_0000 | (frac << 13)
        } else {
            bits = sign | ((exp + 127 - 15) << 23) | (frac << 13)
        }
        return Float(bitPattern: bits)
    }

    static func f32ToF16(_ value: Float) -> UInt16 {
        let bits = value.bitPattern
        let sign = UInt16((bits >> 16) & 0x8000)
        let exp = Int((bits >> 23) & 0xFF) - 127 + 15
        let frac = bits & 0x007F_FFFF
        if exp <= 0 {
            if exp < -10 { return sign }
            let m = (frac | 0x0080_0000) >> UInt32(1 - exp)
            return sign | UInt16((m + 0x0000_1000) >> 13)
        } else if exp >= 31 {
            return sign | 0x7C00
        }
        return sign | UInt16(exp << 10) | UInt16((frac + 0x0000_1000) >> 13)
    }

    static func sha512(_ data: Data) -> [UInt8] {
        Array(SHA512.hash(data: data))
    }

    static func hexString(_ bytes: [UInt8]) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(bytes.count * 2)
        for b in bytes {
            out.append(digits[Int(b >> 4)])
            out.append(digits[Int(b & 0x0F)])
        }
        return String(bytes: out, encoding: .ascii) ?? ""
    }
}

// MARK: - NTB Archive Service (Bi-Directional Importer + Exporter)

enum NTBArchiveService {

    // Notability FlatBuffers PayloadType enum
    private static let ptDocumentSetup: UInt8 = 1
    private static let ptCreateAsset: UInt8 = 2
    private static let ptCreatePage: UInt8 = 3
    private static let ptAudioRecording: UInt8 = 5
    private static let ptInsertChar: UInt8 = 7
    private static let ptInsertString: UInt8 = 8
    private static let ptRemoveChar: UInt8 = 9
    private static let ptRemoveChars: UInt8 = 10
    private static let ptReviveChars: UInt8 = 11
    private static let ptModifyStyle: UInt8 = 12
    private static let ptModifyParagraphStyle: UInt8 = 13
    private static let ptCreateInk: UInt8 = 15
    private static let ptModifyInk: UInt8 = 17
    private static let ptCreateShape: UInt8 = 18
    private static let ptModifyShape: UInt8 = 19
    private static let ptCreateBlock: UInt8 = 22
    private static let ptModifyBlock: UInt8 = 23
    private static let ptModifyPositions: UInt8 = 24
    private static let ptDeleteEntities: UInt8 = 25
    private static let ptCreateConnector: UInt8 = 32

    // Notability standard A4 / Letter reference width & pencil scale calibration
    private static let defaultPageWidth: CGFloat = 612.0
    private static let defaultPageHeight: CGFloat = 792.0
    private static let noteNormalizedPDFWidth: CGFloat = 595.2765
    private static let noteNormalizedPDFHeight: CGFloat = 841.89105
    private static let ntbPencilWidthScale: Double = 0.45 / 0.68
    private static let ntbContentInsetRatio: CGFloat = 1.0 / 38.4
    private static let ntbBundleVersion: UInt16 = 0x001B // Notability 16.16.2 schema version (27)

    enum NTBError: LocalizedError {
        case invalidNTBFile
        case emptyNoteBundle
        case failedToWriteNTB(String)

        var errorDescription: String? {
            switch self {
            case .invalidNTBFile:
                return L10n("无法识别该 .ntb 文件，可能已损坏或格式不受支持。")
            case .emptyNoteBundle:
                return L10n("该 .ntb 文件缺少有效的笔记数据（noteBundle）。")
            case .failedToWriteNTB(let reason):
                return L10nFormat("导出 .ntb 文件失败：%@", reason)
            }
        }
    }

    // MARK: - Decoded Intermediate Models

    private struct DecodedPageDef {
        var id: NTBSeqID
        var width: CGFloat = 0
        var height: CGFloat = 0
        var assetHashHex: String? = nil
        var pdfPageIndex: Int = 0 // 0-based
        var isRoot: Bool = false
        var insertAfter: NTBSeqID? = nil
    }

    private struct DecodedStroke {
        var id: NTBEntityID
        var pageID: NTBSeqID?
        var origin: CGPoint
        var rotation: CGFloat
        var scale: CGPoint
        var tool: Int8 // 0=pen, 1=pencil, 2=highlighter, 3=tape
        var lineStyle: Int8 // 0=variable, 1=uniform, 2=dashed, 3=dotted
        var rgba: (UInt8, UInt8, UInt8, UInt8)
        var width: Double
        var subpaths: [DecodedSubpath]
        var timestampMs: UInt64
        var startTimestampMs: UInt64?
        var durationMs: UInt32?
        var revealed: Bool = false
    }

    private struct DecodedSubpath {
        var points: [CGPoint]
        var pressures: [Double]
        var widthFactors: [Double]
        var opacities: [Double]
    }

    private enum DecodedShapeGeometry {
        case line(start: CGPoint, end: CGPoint, c1: CGPoint?, c2: CGPoint?, endArrow: Bool, startArrow: Bool)
        case polygon([CGPoint])
        case ellipse(origin: CGPoint, size: CGSize)
    }

    private struct DecodedShape {
        var id: NTBEntityID
        var pageID: NTBSeqID?
        var origin: CGPoint
        var geometry: DecodedShapeGeometry
        var rotation: CGFloat
        var tool: Int8
        var lineStyle: Int8
        var strokeRGBA: (UInt8, UInt8, UInt8, UInt8)
        var fillRGBA: (UInt8, UInt8, UInt8, UInt8)?
        var width: Double
    }

    private struct DecodedBlock {
        var id: NTBEntityID
        var pageID: NTBSeqID?
        var kind: UInt8 // 0=text, 1=image, 2=math, 3=table
        var origin: CGPoint
        var size: CGSize
        var rotation: CGFloat
        var zIndex: Int64
        var imageHashHex: String?
        var imageMime: String?
        var imageLogicalSize: CGSize?
        var cropRect: CGRect?
        var stickyColorRGBA: (UInt8, UInt8, UInt8, UInt8)?
        var stickyLineSpacing: Double?
        var inlineString: String?
    }

    private struct DecodedAudio {
        var hashHex: String
        var mime: String
        var startMs: UInt64
        var endMs: UInt64
    }

    private struct TextCharNode {
        var id: NTBSeqID
        var owner: NTBEntityID
        var scalar: Character
    }

    private struct TextStyleOp {
        var startLoc: NTBSeqID?
        var endLoc: NTBSeqID?
        var endAfter: Bool
        var fontSize: Double?
        var fontName: String?
        var colorRGBA: (UInt8, UInt8, UInt8, UInt8)?
        var bold: Bool?
        var italic: Bool?
        var underline: Bool?
        var strikethrough: Bool?
    }

    struct ImportedNTBResult {
        var title: String
        var isWhiteboard: Bool
        var isNotebook: Bool
        var paperStyle: PaperStyle
        var ink: DocumentInkData
        var pdfData: Data?
        var pageCount: Int
        var highResImages: [(id: UUID, image: UIImage)]
        var audioFiles: [(name: String, data: Data)]
    }

    // MARK: - Public Import API

    static func parseNTB(data: Data, fallbackTitle: String) throws -> ImportedNTBResult {
        let entries: [String: Data]
        do {
            entries = try AudioArchiveExporter.readZip(data: data)
        } catch {
            throw NTBError.invalidNTBFile
        }
        guard let bundleData = entries["noteBundle"] ?? entries.first(where: { $0.key.hasSuffix("/noteBundle") })?.value,
              bundleData.count >= 8 else {
            throw NTBError.emptyNoteBundle
        }

        // Index assets by lowercase 128-hex SHA-512 hash (and full path)
        var assetsByHash: [String: (path: String, data: Data)] = [:]
        var pdfAssets: [(path: String, data: Data)] = []
        for (path, blob) in entries where path.lowercased().hasPrefix("assets/") && !blob.isEmpty {
            let fileName = (path as NSString).lastPathComponent
            let stem = (fileName as NSString).deletingPathExtension.lowercased()
            if stem.count == 128 {
                assetsByHash[stem] = (path, blob)
            }
            if fileName.lowercased().hasSuffix(".pdf") {
                pdfAssets.append((path, blob))
            }
        }

        let r = NTBFlatBufferReader(bundleData)
        guard let root = r.rootTable, let rootFields = r.vtableFields(at: root) else {
            throw NTBError.emptyNoteBundle
        }
        let opTables = r.tableVector(root, rootFields, 6)

        // Document metadata defaults
        var docTitle = fallbackTitle
        var isWhiteboard = false
        var docPageWidth = defaultPageWidth
        var docPageHeight = defaultPageHeight
        var paperLineSpacing: Double = 28.0
        var paperBackgroundHex = "#FFFFFF"
        var paperTemplateHint: UInt8? = nil
        var defaultFontName = "Inter"
        var defaultFontSize: Double = 14.0
        var docEntityID = NTBEntityID(site: 0, seq: 0)

        // CRDT Fold State
        var pages: [DecodedPageDef] = []
        var strokesByID: [NTBEntityID: DecodedStroke] = [:]
        var strokeOrder: [NTBEntityID] = []
        var shapesByID: [NTBEntityID: DecodedShape] = [:]
        var shapeOrder: [NTBEntityID] = []
        var blocksByID: [NTBEntityID: DecodedBlock] = [:]
        var blockOrder: [NTBEntityID] = []
        var deletedEntities = Set<NTBEntityID>()
        var audios: [DecodedAudio] = []

        // Text CRDT state
        var textChars: [TextCharNode] = []
        var removedChars = Set<NTBSeqID>()
        var textStyleOps: [TextStyleOp] = []
        var textAnchors: [NTBEntityID: NTBEntityID] = [:] // char-op id -> owning container id

        // Pass 1: find DocumentSetup first so docPageWidth / isWhiteboard are known
        for opPos in opTables {
            guard let of = r.vtableFields(at: opPos),
                  let ptPos = r.fieldPos(opPos, of, 4),
                  r.u8(ptPos) == ptDocumentSetup,
                  let payload = r.offsetField(opPos, of, 5),
                  let pf = r.vtableFields(at: payload) else { continue }
            if let id = r.entityID(opPos, of, 0) {
                docEntityID = id
            }
            if let titleTbl = r.offsetField(payload, pf, 0),
               let tf = r.vtableFields(at: titleTbl),
               let t = r.stringField(titleTbl, tf, 0),
               !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                docTitle = t.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let font = r.stringField(payload, pf, 4), !font.isEmpty {
                defaultFontName = font
            }
            if let fsPos = r.fieldPos(payload, pf, 5), let fs = r.f32(fsPos), fs.isFinite, fs >= 6, fs <= 144 {
                defaultFontSize = Double(fs)
            }
            if let modePos = r.fieldPos(payload, pf, 6), let mode = r.u8(modePos) {
                // Verified on Notability 16.16.2 samples: 2 = Infinite Whiteboard, 0 = Paged Note
                isWhiteboard = (mode == 2)
            }
            if let setBg = r.offsetField(payload, pf, 1),
               let sbf = r.vtableFields(at: setBg),
               let paper = r.offsetField(setBg, sbf, 0),
               let ppf = r.vtableFields(at: paper) {
                if let size = r.pairField(paper, ppf, 3), size.x > 50, size.y > 50, size.x < 10000, size.y < 10000 {
                    docPageWidth = size.x
                    docPageHeight = size.y
                }
                if let ps = r.offsetField(paper, ppf, 0),
                   let psf = r.vtableFields(at: ps) {
                    if let spPos = r.fieldPos(ps, psf, 1), let sp = r.f32(spPos), sp.isFinite, sp >= 8, sp <= 120 {
                        paperLineSpacing = Double(sp)
                    }
                    if let rgba = r.rgbaField(ps, psf, 4), rgba.3 > 0 {
                        paperBackgroundHex = NTBEncode.hex(r: rgba.0, g: rgba.1, b: rgba.2)
                    }
                    if let idxPos = r.fieldPos(ps, psf, 5), let idx = r.u8(idxPos) {
                        paperTemplateHint = idx
                    }
                }
            }
            break
        }

        // Pass 2: fold every op in chronological log order
        for (opIdx, opPos) in opTables.enumerated() {
            guard let of = r.vtableFields(at: opPos),
                  let ptPos = r.fieldPos(opPos, of, 4),
                  let pt = r.u8(ptPos),
                  let payload = r.offsetField(opPos, of, 5),
                  let pf = r.vtableFields(at: payload) else { continue }
            let entityID = r.entityID(opPos, of, 0)
            let opTsMs = r.fieldPos(opPos, of, 1).flatMap { r.u64($0) } ?? 0
            let opStartTsMs = r.fieldPos(opPos, of, 3).flatMap { r.u64($0) }

            switch pt {
            case ptCreatePage:
                guard let id = entityID else { continue }
                let pageCount: Int = {
                    if let pos = r.fieldPos(payload, pf, 2), let v = r.u32(pos), v >= 1, v <= 10000 {
                        return Int(v)
                    }
                    return 1
                }()
                let locID = r.seqID(payload, pf, 0)
                let isRoot = (locID == nil)

                var bgW: CGFloat = 0
                var bgH: CGFloat = 0
                var hashHex: String? = nil
                var pageOffset = 0
                var cropBoxes: [CGSize] = []

                if let bg = r.offsetField(payload, pf, 1), let bf = r.vtableFields(at: bg) {
                    if let sz = r.pairField(bg, bf, 3), sz.x >= 50, sz.y >= 50, sz.x <= 10000, sz.y <= 10000 {
                        bgW = sz.x
                        bgH = sz.y
                    }
                    if let pdfAsset = r.offsetField(bg, bf, 1), let af = r.vtableFields(at: pdfAsset) {
                        if let offPos = r.fieldPos(pdfAsset, af, 4), let offVal = r.u32(offPos) {
                            pageOffset = Int(offVal)
                        }
                        if let pts = r.pointVector(pdfAsset, af, 5) {
                            cropBoxes = pts.map { CGSize(width: $0.x, height: $0.y) }
                        }
                        if let meta = r.offsetField(pdfAsset, af, 0), let mf = r.vtableFields(at: meta) {
                            for slot in 0..<mf.count {
                                if let hPos = r.fieldPos(meta, mf, slot),
                                   let hData = r.bytes(hPos, length: 64) {
                                    hashHex = NTBEncode.hexString(Array(hData))
                                    break
                                }
                            }
                        }
                    }
                }

                func upsertPage(_ def: DecodedPageDef) {
                    if let existingIdx = pages.firstIndex(where: { $0.id == def.id }) {
                        if def.width > 0 && def.height > 0 {
                            pages[existingIdx].width = def.width
                            pages[existingIdx].height = def.height
                        }
                        if let h = def.assetHashHex {
                            if pages[existingIdx].assetHashHex != h || pages[existingIdx].pdfPageIndex == 0 {
                                pages[existingIdx].assetHashHex = h
                                pages[existingIdx].pdfPageIndex = def.pdfPageIndex
                            }
                        }
                    } else if let after = def.insertAfter,
                              let afterIdx = pages.firstIndex(where: { $0.id == after }) {
                        pages.insert(def, at: afterIdx + 1)
                    } else {
                        pages.append(def)
                    }
                }

                var prevAnchor = locID
                for sib in 0..<pageCount {
                    let srcIdx = pageOffset + sib
                    let box = srcIdx < cropBoxes.count ? cropBoxes[srcIdx] : CGSize(width: bgW, height: bgH)
                    let def = DecodedPageDef(
                        id: NTBSeqID(site: id.site, seq: id.seq, index: UInt32(sib)),
                        width: box.width > 50 ? box.width : bgW,
                        height: box.height > 50 ? box.height : bgH,
                        assetHashHex: hashHex,
                        pdfPageIndex: srcIdx,
                        isRoot: isRoot,
                        insertAfter: prevAnchor
                    )
                    upsertPage(def)
                    prevAnchor = def.id
                }
                if pageCount == 1, let loc = locID, let hashHex,
                   let rootIdx = pages.firstIndex(where: { $0.id == loc && $0.isRoot }) {
                    if bgW > 50 && bgH > 50 {
                        pages[rootIdx].width = bgW
                        pages[rootIdx].height = bgH
                    }
                    pages[rootIdx].assetHashHex = hashHex
                    pages[rootIdx].pdfPageIndex = pageOffset
                }

            case ptCreateInk:
                guard let id = entityID,
                      let origin = r.pairField(payload, pf, 1),
                      let blob = r.byteVector(payload, pf, 9) else { continue }
                let pageID = r.seqID(payload, pf, 0)
                let rotation = CGFloat(r.fieldPos(payload, pf, 2).flatMap { r.f32($0) } ?? 0)
                let rawScale = r.pairField(payload, pf, 3) ?? CGPoint(x: 1, y: 1)
                let scale = CGPoint(
                    x: abs(rawScale.x) > 1e-4 ? rawScale.x : 1,
                    y: abs(rawScale.y) > 1e-4 ? rawScale.y : 1
                )
                let tool = r.fieldPos(payload, pf, 4).flatMap { r.i8($0) } ?? 0
                let lineStyle = r.fieldPos(payload, pf, 5).flatMap { r.i8($0) } ?? (tool == 0 ? 0 : 1)
                let revealedFlag = (tool == 3) && ((r.fieldPos(payload, pf, 6).flatMap { r.u8($0) } ?? 0) != 0)
                let rgba = r.rgbaField(payload, pf, 7) ?? (0, 0, 0, 255)
                let width = Double(r.fieldPos(payload, pf, 8).flatMap { r.f32($0) } ?? 1.5)
                let durationMs = r.fieldPos(payload, pf, 15).flatMap { r.u32($0) }
                let subpaths = decodeInkPath(blob, origin: origin, scale: scale, rotation: rotation)
                guard !subpaths.isEmpty else { continue }
                if strokesByID[id] == nil { strokeOrder.append(id) }
                strokesByID[id] = DecodedStroke(
                    id: id,
                    pageID: pageID,
                    origin: origin,
                    rotation: rotation,
                    scale: scale,
                    tool: tool,
                    lineStyle: lineStyle,
                    rgba: rgba,
                    width: max(0.2, width),
                    subpaths: subpaths,
                    timestampMs: opTsMs,
                    startTimestampMs: opStartTsMs,
                    durationMs: durationMs,
                    revealed: revealedFlag
                )

            case ptModifyInk:
                let targets = r.entityIDVector(payload, pf, 0)
                let newOrigin = r.pairField(payload, pf, 2)
                let newColor = r.rgbaField(payload, pf, 6)
                let newWidth = r.fieldPos(payload, pf, 7).flatMap { r.f32($0) }.map { Double($0) }
                let newBlob = r.byteVector(payload, pf, 8)
                for tid in targets {
                    guard var stroke = strokesByID[tid] else { continue }
                    if let o = newOrigin {
                        let dx = o.x - stroke.origin.x
                        let dy = o.y - stroke.origin.y
                        stroke.origin = o
                        for si in stroke.subpaths.indices {
                            for pi in stroke.subpaths[si].points.indices {
                                stroke.subpaths[si].points[pi].x += dx
                                stroke.subpaths[si].points[pi].y += dy
                            }
                        }
                    }
                    if let c = newColor { stroke.rgba = c }
                    if let w = newWidth, w.isFinite, w > 0 { stroke.width = w }
                    if let blob = newBlob {
                        let decoded = decodeInkPath(blob, origin: stroke.origin, scale: stroke.scale, rotation: stroke.rotation)
                        if !decoded.isEmpty { stroke.subpaths = decoded }
                    }
                    strokesByID[tid] = stroke
                }

            case ptCreateShape:
                guard let id = entityID,
                      let origin = r.pairField(payload, pf, 1),
                      let defTypePos = r.fieldPos(payload, pf, 4),
                      let defType = r.u8(defTypePos),
                      let defTbl = r.offsetField(payload, pf, 5) else { continue }
                let pageID = r.seqID(payload, pf, 0)
                let rotation = CGFloat(r.fieldPos(payload, pf, 2).flatMap { r.f32($0) } ?? 0)
                let tool = r.fieldPos(payload, pf, 6).flatMap { r.i8($0) } ?? 0
                let lineStyle = r.fieldPos(payload, pf, 7).flatMap { r.i8($0) } ?? 1
                let strokeRGBA = r.rgbaField(payload, pf, 9) ?? (0, 0, 0, 255)
                let width = Double(r.fieldPos(payload, pf, 10).flatMap { r.f32($0) } ?? 1.5)
                let fillRGBA = r.rgbaField(payload, pf, 11).flatMap { $0.3 > 0 ? $0 : nil }
                guard let geom = parseShapeGeometry(r, defType: defType, defTbl: defTbl, origin: origin) else { continue }
                if shapesByID[id] == nil { shapeOrder.append(id) }
                shapesByID[id] = DecodedShape(
                    id: id,
                    pageID: pageID,
                    origin: origin,
                    geometry: geom,
                    rotation: rotation,
                    tool: tool,
                    lineStyle: lineStyle,
                    strokeRGBA: strokeRGBA,
                    fillRGBA: fillRGBA,
                    width: max(0.3, width)
                )

            case ptModifyShape:
                let targets = r.entityIDVector(payload, pf, 0)
                let newOrigin = r.pairField(payload, pf, 2)
                let newRotation = r.fieldPos(payload, pf, 3).flatMap { r.f32($0) }.map { CGFloat($0) }
                let newDefType = r.fieldPos(payload, pf, 5).flatMap { r.u8($0) }
                let newDefTbl = r.offsetField(payload, pf, 6)
                let newColor = r.rgbaField(payload, pf, 10)
                let newBorder = r.fieldPos(payload, pf, 11).flatMap { r.f32($0) }.map { Double($0) }
                let newFill = r.rgbaField(payload, pf, 12)
                for tid in targets {
                    guard var sh = shapesByID[tid] else { continue }
                    if let o = newOrigin {
                        let dx = o.x - sh.origin.x
                        let dy = o.y - sh.origin.y
                        sh.origin = o
                        sh.geometry = shiftShapeGeometry(sh.geometry, dx: dx, dy: dy)
                    }
                    if let rot = newRotation, rot.isFinite { sh.rotation = rot }
                    if let dt = newDefType, let tbl = newDefTbl,
                       let updatedGeom = parseShapeGeometry(r, defType: dt, defTbl: tbl, origin: sh.origin) {
                        sh.geometry = updatedGeom
                    }
                    if let c = newColor { sh.strokeRGBA = c }
                    if let w = newBorder, w.isFinite, w >= 0 { sh.width = w }
                    if let f = newFill { sh.fillRGBA = f.3 > 0 ? f : nil }
                    shapesByID[tid] = sh
                }

            case ptCreateConnector:
                // Verified on Notability 16.16.2 f2_note:
                // f0/f1 = start anchor union (type 2 = inline 20B {PageId 12B, Point2D 8B})
                // f2/f3 = end anchor union (type 2 = inline 20B {PageId 12B, Point2D 8B})
                // f4 = lineStyle (1=solid, 2=dashed, 3=dotted)
                // f6 = startArrowhead, f7 = endArrowhead (2=arrow)
                // f10 = RGBA, f11 = width f32
                guard let id = entityID else { continue }
                let startType = r.fieldPos(payload, pf, 0).flatMap { r.u8($0) } ?? 0
                let endType = r.fieldPos(payload, pf, 2).flatMap { r.u8($0) } ?? 0
                guard startType == 2, endType == 2,
                      let sPos = r.offsetField(payload, pf, 1),
                      let ePos = r.offsetField(payload, pf, 3),
                      let sSite = r.u16(sPos), let sSeq = r.u32(sPos + 4), let sIdx = r.u32(sPos + 8),
                      let sx = r.f32(sPos + 12), let sy = r.f32(sPos + 16),
                      let ex = r.f32(ePos + 12), let ey = r.f32(ePos + 16),
                      sx.isFinite, sy.isFinite, ex.isFinite, ey.isFinite else { continue }
                let pageID = NTBSeqID(site: sSite, seq: sSeq, index: sIdx)
                let startPt = CGPoint(x: CGFloat(sx), y: CGFloat(sy))
                let endPt = CGPoint(x: CGFloat(ex), y: CGFloat(ey))
                let lineStyle = r.fieldPos(payload, pf, 4).flatMap { r.i8($0) } ?? 1
                let startArrow = (r.fieldPos(payload, pf, 6).flatMap { r.u8($0) } ?? 0) != 0
                let endArrow = (r.fieldPos(payload, pf, 7).flatMap { r.u8($0) } ?? 0) != 0
                let rgba = r.rgbaField(payload, pf, 10) ?? (0, 0, 0, 255)
                let width = Double(r.fieldPos(payload, pf, 11).flatMap { r.f32($0) } ?? 1.5)
                if shapesByID[id] == nil { shapeOrder.append(id) }
                shapesByID[id] = DecodedShape(
                    id: id,
                    pageID: pageID,
                    origin: startPt,
                    geometry: .line(start: startPt, end: endPt, c1: nil, c2: nil, endArrow: endArrow, startArrow: startArrow),
                    rotation: 0,
                    tool: 0,
                    lineStyle: lineStyle,
                    strokeRGBA: rgba,
                    fillRGBA: nil,
                    width: max(0.5, width)
                )

            case ptCreateBlock:
                guard let id = entityID else { continue }
                let kind = r.fieldPos(payload, pf, 0).flatMap { r.u8($0) } ?? 0
                let pageID = r.seqID(payload, pf, 2)
                let origin = r.pairField(payload, pf, 3) ?? .zero
                let rotation = CGFloat(r.fieldPos(payload, pf, 4).flatMap { r.f32($0) } ?? 0)
                let sizePt = r.pairField(payload, pf, 6) ?? CGPoint(x: 200, y: 120)
                let zIndex = r.fieldPos(payload, pf, 9).flatMap { r.u64($0) }.map { Int64(bitPattern: $0) } ?? Int64(opIdx)

                var imgHashHex: String? = nil
                var imgMime: String? = nil
                var imgLogical: CGSize? = nil
                if let media = r.offsetField(payload, pf, 10), let mf = r.vtableFields(at: media) {
                    if let lsz = r.pairField(media, mf, 1), lsz.x > 0, lsz.y > 0 {
                        imgLogical = CGSize(width: lsz.x, height: lsz.y)
                    }
                    if let asset = r.offsetField(media, mf, 0), let af = r.vtableFields(at: asset) {
                        if let hPos = r.fieldPos(asset, af, 0), let hData = r.bytes(hPos, length: 64) {
                            imgHashHex = NTBEncode.hexString(Array(hData))
                        }
                        imgMime = r.stringField(asset, af, 2)
                    }
                }

                var cropRect: CGRect? = nil
                if let cPos = r.fieldPos(payload, pf, 11),
                   let cx = r.f32(cPos), let cy = r.f32(cPos + 4),
                   let cw = r.f32(cPos + 8), let ch = r.f32(cPos + 12),
                   cw > 0, ch > 0 {
                    cropRect = CGRect(x: CGFloat(cx), y: CGFloat(cy), width: CGFloat(cw), height: CGFloat(ch))
                }

                let inlineStr = r.stringField(payload, pf, 13) ?? r.stringField(payload, pf, 12)

                var stickyColor: (UInt8, UInt8, UInt8, UInt8)? = nil
                var stickySpacing: Double? = nil
                if let paper = r.offsetField(payload, pf, 15), let ppf = r.vtableFields(at: paper) {
                    if let spPos = r.fieldPos(paper, ppf, 1), let sp = r.f32(spPos), sp > 0 {
                        stickySpacing = Double(sp)
                    }
                    if let col = r.rgbaField(paper, ppf, 4), col.3 > 0 {
                        stickyColor = col
                    }
                }

                if blocksByID[id] == nil { blockOrder.append(id) }
                blocksByID[id] = DecodedBlock(
                    id: id,
                    pageID: pageID,
                    kind: kind,
                    origin: origin,
                    size: CGSize(width: max(8, sizePt.x), height: max(8, sizePt.y)),
                    rotation: rotation,
                    zIndex: zIndex,
                    imageHashHex: imgHashHex,
                    imageMime: imgMime,
                    imageLogicalSize: imgLogical,
                    cropRect: cropRect,
                    stickyColorRGBA: stickyColor,
                    stickyLineSpacing: stickySpacing,
                    inlineString: inlineStr
                )

            case ptModifyBlock:
                let targets = r.entityIDVector(payload, pf, 0)
                let newPage = r.seqID(payload, pf, 2)
                let newOrigin = r.pairField(payload, pf, 3)
                let newRot = r.fieldPos(payload, pf, 4).flatMap { r.f32($0) }.map { CGFloat($0) }
                let newSize = r.pairField(payload, pf, 6)
                for tid in targets {
                    guard var bl = blocksByID[tid] else { continue }
                    if let p = newPage { bl.pageID = p }
                    if let o = newOrigin { bl.origin = o }
                    if let rot = newRot, rot.isFinite { bl.rotation = rot }
                    if let sz = newSize, sz.x > 1, sz.y > 1 {
                        bl.size = CGSize(width: sz.x, height: sz.y)
                    }
                    blocksByID[tid] = bl
                }

            case ptModifyPositions:
                let mods = r.tableVector(payload, pf, 0)
                for mp in mods {
                    guard let mf = r.vtableFields(at: mp),
                          let tid = r.entityID(mp, mf, 0) else { continue }
                    let newPage = r.seqID(mp, mf, 1)
                    let newOrigin = r.pairField(mp, mf, 2)
                    if var stroke = strokesByID[tid] {
                        if let p = newPage { stroke.pageID = p }
                        if let o = newOrigin {
                            let dx = o.x - stroke.origin.x
                            let dy = o.y - stroke.origin.y
                            stroke.origin = o
                            for si in stroke.subpaths.indices {
                                for pi in stroke.subpaths[si].points.indices {
                                    stroke.subpaths[si].points[pi].x += dx
                                    stroke.subpaths[si].points[pi].y += dy
                                }
                            }
                        }
                        strokesByID[tid] = stroke
                    } else if var sh = shapesByID[tid] {
                        if let p = newPage { sh.pageID = p }
                        if let o = newOrigin {
                            let dx = o.x - sh.origin.x
                            let dy = o.y - sh.origin.y
                            sh.origin = o
                            sh.geometry = shiftShapeGeometry(sh.geometry, dx: dx, dy: dy)
                        }
                        shapesByID[tid] = sh
                    } else if var bl = blocksByID[tid] {
                        if let p = newPage { bl.pageID = p }
                        if let o = newOrigin { bl.origin = o }
                        blocksByID[tid] = bl
                    }
                }

            case ptDeleteEntities:
                for id in r.entityIDVector(payload, pf, 0) {
                    deletedEntities.insert(id)
                }
                for id in r.entityIDVector(payload, pf, 1) {
                    deletedEntities.remove(id)
                }

            case ptInsertChar, ptInsertString:
                let anchor = r.seqID(payload, pf, 0)
                let explicitOwner = r.entityID(payload, pf, 2)
                let baseSeq = r.seqID(payload, pf, 2)
                let resolvedOwner: NTBEntityID = {
                    if let eo = explicitOwner, blocksByID[eo] != nil {
                        return eo
                    }
                    if let a = anchor {
                        let aid = NTBEntityID(site: a.site, seq: a.seq)
                        if blocksByID[aid] != nil { return aid }
                        if let mapped = textAnchors[aid] { return mapped }
                    }
                    return docEntityID
                }()
                let baseSite = entityID?.site ?? baseSeq?.site ?? 0
                let baseTS = entityID?.seq ?? baseSeq?.seq ?? 0
                let baseIdx: UInt32 = (explicitOwner != nil && blocksByID[explicitOwner!] != nil) ? 0 : (baseSeq?.index ?? 0)
                if let eid = entityID {
                    textAnchors[eid] = resolvedOwner
                }

                let insertPos: Int = {
                    if let a = anchor {
                        if let idx = textChars.lastIndex(where: { $0.owner == resolvedOwner && $0.id.site == a.site && $0.id.seq == a.seq && $0.id.index <= a.index }) {
                            return idx + 1
                        }
                        if let idx = textChars.lastIndex(where: { $0.owner == resolvedOwner && $0.id.site == a.site && $0.id.seq == a.seq }) {
                            return idx + 1
                        }
                    }
                    return textChars.count
                }()

                if pt == ptInsertChar {
                    if let cpPos = r.fieldPos(payload, pf, 1),
                       let cp = r.u32(cpPos),
                       let scalar = UnicodeScalar(cp) {
                        let ch = Character(scalar)
                        let node = TextCharNode(
                            id: NTBSeqID(site: baseSite, seq: baseTS, index: baseIdx),
                            owner: resolvedOwner,
                            scalar: ch
                        )
                        textChars.insert(node, at: min(insertPos, textChars.count))
                    }
                } else if let str = r.stringField(payload, pf, 1) {
                    var nodes: [TextCharNode] = []
                    nodes.reserveCapacity(str.count)
                    var utf16Offset: UInt32 = 0
                    for ch in str {
                        nodes.append(TextCharNode(
                            id: NTBSeqID(site: baseSite, seq: baseTS, index: baseIdx + utf16Offset),
                            owner: resolvedOwner,
                            scalar: ch
                        ))
                        utf16Offset += UInt32(ch.utf16.count)
                    }
                    textChars.insert(contentsOf: nodes, at: min(insertPos, textChars.count))
                }

            case ptRemoveChar:
                for slot in [0, 1] {
                    if let sid = r.seqID(payload, pf, slot) {
                        removedChars.insert(sid)
                    }
                }

            case ptRemoveChars, ptReviveChars:
                let revive = (pt == ptReviveChars)
                var ids = r.seqIDVector(payload, pf, 0)
                if let single = r.seqID(payload, pf, 1) { ids.append(single) }
                for sid in ids {
                    if revive { removedChars.remove(sid) } else { removedChars.insert(sid) }
                }

            case ptModifyStyle:
                let startLoc = r.seqID(payload, pf, 0)
                let endLoc = r.seqID(payload, pf, 1)
                let endAfter: Bool = {
                    if let pos = r.fieldPos(payload, pf, 1), let b = r.u8(pos + 12) { return b != 0 }
                    return true
                }()
                let colRGBA: (UInt8, UInt8, UInt8, UInt8)? = {
                    guard let sub = r.offsetField(payload, pf, 9), let sf = r.vtableFields(at: sub) else { return nil }
                    return r.rgbaField(sub, sf, 0)
                }()
                textStyleOps.append(TextStyleOp(
                    startLoc: startLoc,
                    endLoc: endLoc,
                    endAfter: endAfter,
                    fontSize: r.nestedF32(payload, pf, outer: 8, inner: 0).map { Double($0) },
                    fontName: r.nestedString(payload, pf, outer: 7, inner: 0),
                    colorRGBA: colRGBA,
                    bold: r.nestedBool(payload, pf, outer: 3, inner: 0),
                    italic: r.nestedBool(payload, pf, outer: 4, inner: 0),
                    underline: r.nestedBool(payload, pf, outer: 5, inner: 0),
                    strikethrough: r.nestedBool(payload, pf, outer: 11, inner: 0)
                ))

            case ptAudioRecording:
                // Verified on f2_note & f3_wb2:
                // f0 -> AudioInfo { f0 -> AssetMetadata { f0: 64B hash, f1: name, f2: mime, f3: size } }
                // f1 = start_ms u64, f2 = end_ms u64
                if let audioInfo = r.offsetField(payload, pf, 0),
                   let aif = r.vtableFields(at: audioInfo),
                   let asset = r.offsetField(audioInfo, aif, 0),
                   let af = r.vtableFields(at: asset),
                   let hPos = r.fieldPos(asset, af, 0),
                   let hData = r.bytes(hPos, length: 64) {
                    let hashHex = NTBEncode.hexString(Array(hData))
                    let mime = r.stringField(asset, af, 2) ?? "audio/mp4"
                    let startMs = r.fieldPos(payload, pf, 1).flatMap { r.u64($0) } ?? opTsMs
                    let endMs = r.fieldPos(payload, pf, 2).flatMap { r.u64($0) } ?? startMs
                    audios.append(DecodedAudio(hashHex: hashHex, mime: mime, startMs: startMs, endMs: endMs))
                }

            default:
                break
            }
        }

        // Build ordered page table & map PageID -> 0-based page index
        if pages.isEmpty {
            pages.append(DecodedPageDef(id: NTBSeqID(site: 0, seq: 1, index: 0), width: docPageWidth, height: docPageHeight, isRoot: true))
        }
        // Fallback: if no page explicitly referenced a PDF hash, but there is exactly 1 PDF in assets/, bind it!
        if !isWhiteboard && !pages.contains(where: { $0.assetHashHex != nil }) && pdfAssets.count == 1,
           let pdfDoc = PDFDocument(data: pdfAssets[0].data), pdfDoc.pageCount > 0 {
            let fileName = (pdfAssets[0].path as NSString).lastPathComponent
            let stem = (fileName as NSString).deletingPathExtension.lowercased()
            let existingRoot = pages.first?.id ?? NTBSeqID(site: 0, seq: 1, index: 0)
            pages = (0..<pdfDoc.pageCount).map { idx in
                let box = pdfDoc.page(at: idx)?.bounds(for: .cropBox).size ?? CGSize(width: docPageWidth, height: docPageHeight)
                return DecodedPageDef(
                    id: NTBSeqID(site: existingRoot.site, seq: existingRoot.seq, index: UInt32(idx)),
                    width: box.width,
                    height: box.height,
                    assetHashHex: stem,
                    pdfPageIndex: idx,
                    isRoot: idx == 0
                )
            }
        }

        // Collect all referenced page IDs from live entities so nothing gets dropped
        var pageIDToIndex: [NTBSeqID: Int] = [:]
        for (idx, p) in pages.enumerated() {
            pageIDToIndex[p.id] = idx
        }
        func resolvePageIndex(_ pid: NTBSeqID?) -> Int {
            if isWhiteboard { return 0 }
            guard let pid else { return 0 }
            if let exact = pageIDToIndex[pid] { return exact }
            if Int(pid.index) < pages.count { return Int(pid.index) }
            // Expand blank pages if an entity lives on a higher page index
            while pages.count <= Int(pid.index) {
                let nextIdx = pages.count
                let newID = NTBSeqID(site: pid.site, seq: pid.seq, index: UInt32(nextIdx))
                pageIDToIndex[newID] = nextIdx
                pages.append(DecodedPageDef(id: newID, width: docPageWidth, height: docPageHeight))
            }
            return Int(pid.index)
        }

        // Build final PDF backing document (for paged notes) and per-page coordinate transforms
        var pdfCache: [String: PDFDocument] = [:]
        var hasAnyPDFBackground = false
        for p in pages {
            if let h = p.assetHashHex, let entry = assetsByHash[h], pdfCache[h] == nil {
                if let doc = PDFDocument(data: entry.data) {
                    pdfCache[h] = doc
                    hasAnyPDFBackground = true
                }
            }
        }

        // Per-page (scaleX, scaleY, insetX) from NTB coordinates -> InkPage page coordinates
        var pageTransforms: [(scaleX: CGFloat, scaleY: CGFloat, insetX: CGFloat)] = []
        var assembledPDFData: Data? = nil

        if !isWhiteboard {
            let outPDF = PDFDocument()
            for (idx, p) in pages.enumerated() {
                if let h = p.assetHashHex, let srcPDF = pdfCache[h],
                   let srcPage = srcPDF.page(at: max(0, min(srcPDF.pageCount - 1, p.pdfPageIndex))) {
                    outPDF.insert(srcPage, at: idx)
                    let pdfSize = srcPage.bounds(for: .cropBox).size
                    // Notability normalizes PDF pages to width `NOTE_W` (or `p.width` if matching crop box)
                    let ntbW = p.width > 50 ? p.width : noteNormalizedPDFWidth
                    let ntbH = p.height > 50 ? p.height : (ntbW * pdfSize.height / max(1, pdfSize.width))
                    let sx = pdfSize.width / max(1, ntbW)
                    let sy = pdfSize.height / max(1, ntbH)
                    pageTransforms.append((sx, sy, 0))
                } else {
                    let w = p.width > 50 ? p.width : docPageWidth
                    let h = p.height > 50 ? p.height : docPageHeight
                    let blankData = DocumentStore.blankPDFData(pageSize: CGSize(width: w, height: h), pages: 1)
                    if let blankDoc = PDFDocument(data: blankData), let blankPage = blankDoc.page(at: 0) {
                        outPDF.insert(blankPage, at: idx)
                    }
                    // Blank/ruled Notability paper applies horizontal content inset (pageWidth / 38.4)
                    let inset = hasAnyPDFBackground ? 0 : (w * ntbContentInsetRatio)
                    pageTransforms.append((1, 1, inset))
                }
            }
            assembledPDFData = outPDF.dataRepresentation()
        } else {
            pageTransforms.append((1, 1, 0))
        }

        func transformPoint(_ pt: CGPoint, pageIdx: Int) -> CGPoint {
            let xf: (scaleX: CGFloat, scaleY: CGFloat, insetX: CGFloat) = pageIdx < pageTransforms.count ? pageTransforms[pageIdx] : (1, 1, 0)
            return CGPoint(x: (pt.x - xf.insetX) * xf.scaleX, y: pt.y * xf.scaleY)
        }

        func transformWidth(_ w: Double, pageIdx: Int) -> Double {
            let xf: (scaleX: CGFloat, scaleY: CGFloat, insetX: CGFloat) = pageIdx < pageTransforms.count ? pageTransforms[pageIdx] : (1, 1, 0)
            return w * Double((xf.scaleX + xf.scaleY) * 0.5)
        }

        // Resolve paper template style
        let resolvedTemplate: PageTemplate = {
            if hasAnyPDFBackground && !isWhiteboard { return .none }
            if isWhiteboard { return .dotted }
            if paperTemplateHint == 0 { return .none }
            return .lined
        }()
        let paperStyle = PaperStyle(
            template: resolvedTemplate,
            backgroundHex: paperBackgroundHex,
            lineSpacing: paperLineSpacing,
            sheetSize: (abs(docPageWidth - 612) < 4 && abs(docPageHeight - 792) < 4) ? "Letter" : "A4",
            landscape: docPageWidth > docPageHeight
        )

        var ink = DocumentInkData(template: resolvedTemplate, paperStyle: paperStyle)
        let defaultLayerID = ink.layers.first?.id
        ink.activeLayerID = defaultLayerID

        var highResImages: [(id: UUID, image: UIImage)] = []
        var wbBounds = CGRect.null
        var stackCounter = 1

        func expandWB(_ pt: CGPoint) {
            guard isWhiteboard else { return }
            let r = CGRect(x: pt.x, y: pt.y, width: 1, height: 1)
            wbBounds = wbBounds.isNull ? r : wbBounds.union(r)
        }

        // 1) Convert live strokes & tape
        for id in strokeOrder where !deletedEntities.contains(id) {
            guard let s = strokesByID[id] else { continue }
            let pIdx = resolvePageIndex(s.pageID)
            let hex = NTBEncode.hex(r: s.rgba.0, g: s.rgba.1, b: s.rgba.2)
            let alpha = Double(s.rgba.3) / 255.0
            let createdDate: Date = {
                if let start = s.startTimestampMs, start > 1_000_000_000_000 {
                    return Date(timeIntervalSince1970: Double(start) / 1000.0)
                }
                if s.timestampMs > 1_000_000_000_000 {
                    return Date(timeIntervalSince1970: Double(s.timestampMs) / 1000.0)
                }
                return Date()
            }()
            let totalDurationSec = max(0.05, Double(s.durationMs ?? 120) / 1000.0)

            for sub in s.subpaths where !sub.points.isEmpty {
                let n = sub.points.count
                var inkPoints: [InkPoint] = []
                inkPoints.reserveCapacity(max(2, n))
                for i in 0..<n {
                    let mapped = transformPoint(sub.points[i], pageIdx: pIdx)
                    expandWB(mapped)
                    let wf = i < sub.widthFactors.count ? sub.widthFactors[i] : 1.0
                    let pr = i < sub.pressures.count ? sub.pressures[i] : 0.5
                    // Combine Notability fractional width / pressure into calibrated InkPage pressure
                    let effectivePressure = BrushMath.clamp((s.lineStyle == 0 ? wf * 0.55 : pr), 0.12, 1.0)
                    let t = n > 1 ? totalDurationSec * Double(i) / Double(n - 1) : 0
                    inkPoints.append(InkPoint(
                        x: Double(mapped.x),
                        y: Double(mapped.y),
                        pressure: effectivePressure,
                        altitude: .pi * 0.42,
                        azimuth: 0,
                        time: t
                    ))
                }
                if inkPoints.count == 1 {
                    var p2 = inkPoints[0]
                    p2.x += 0.25
                    p2.time = 0.02
                    inkPoints.append(p2)
                }

                // Tool 3 = Notability Tape!
                if s.tool == 3 {
                    let tapeW = max(10.0, transformWidth(s.width, pageIdx: pIdx))
                    let tape = TapeAnnotation(
                        stackRank: stackCounter,
                        id: UUID(),
                        points: inkPoints,
                        width: tapeW,
                        colorHex: hex,
                        revealed: s.revealed,
                        layerID: defaultLayerID
                    )
                    stackCounter += 1
                    var arr = ink.tapes(for: pIdx)
                    arr.append(tape)
                    ink.tapePages[String(pIdx)] = arr
                    continue
                }

                let inkTool: ToolKind
                var scaledWidth = transformWidth(s.width, pageIdx: pIdx)
                let inkLineStyle: StrokeLineStyle
                switch s.lineStyle {
                case 2: inkLineStyle = .dashed
                case 3: inkLineStyle = .dotted
                case 1: inkLineStyle = .uniform
                default: inkLineStyle = .variable
                }

                switch s.tool {
                case 1:
                    inkTool = .pencil
                    scaledWidth = max(0.5, scaledWidth * ntbPencilWidthScale * 1.45)
                case 2:
                    inkTool = .highlighter
                    scaledWidth = max(2.0, scaledWidth * 2.0)
                default:
                    inkTool = (inkLineStyle == .variable) ? .aeroPen : .ballpoint
                    scaledWidth = max(0.4, scaledWidth * 1.15)
                }

                var stroke = InkStroke(
                    stackRank: stackCounter,
                    id: UUID(),
                    tool: inkTool,
                    colorHex: hex,
                    baseWidth: scaledWidth,
                    pressureSensitivity: inkLineStyle == .variable ? 0.72 : 0.0,
                    nibAngleDegrees: nil,
                    tipSharpness: 0.35,
                    velocityThinning: inkLineStyle == .variable,
                    points: inkPoints,
                    createdAt: createdDate,
                    layerID: defaultLayerID,
                    tiltShading: inkTool == .pencil ? true : nil,
                    minWidthFactor: 0.32,
                    shapeKind: nil,
                    shapeRoundedCorners: nil,
                    lineStyle: inkLineStyle,
                    highlighterOpacity: inkTool == .highlighter ? BrushMath.clamp(alpha > 0.05 ? alpha : 0.42, 0.12, 0.85) : nil,
                    writtenAt: createdDate,
                    graphiteSeed: inkTool == .pencil ? UInt32.random(in: 1...UInt32.max) : nil,
                    pencilOpacity: inkTool == .pencil ? 0.82 : nil,
                    inkVersion: inkTool == .pencil ? 11 : nil
                )
                if inkTool == .aeroPen {
                    stroke.calibratedPressure = true
                }
                stackCounter += 1
                var arr = ink.strokes(for: pIdx)
                arr.append(stroke)
                ink.setStrokes(arr, for: pIdx)
            }
        }

        // 2) Convert live shapes & connectors
        for id in shapeOrder where !deletedEntities.contains(id) {
            guard let sh = shapesByID[id] else { continue }
            let pIdx = resolvePageIndex(sh.pageID)
            let strokeHex = NTBEncode.hex(r: sh.strokeRGBA.0, g: sh.strokeRGBA.1, b: sh.strokeRGBA.2)
            let width = max(0.5, transformWidth(sh.width, pageIdx: pIdx))
            let lineStyle: StrokeLineStyle = {
                switch sh.lineStyle {
                case 2: return .dashed
                case 3: return .dotted
                default: return .uniform
                }
            }()
            let fillHex = sh.fillRGBA.map { NTBEncode.hex(r: $0.0, g: $0.1, b: $0.2) }
            let fillAlpha = sh.fillRGBA.map { Double($0.3) / 255.0 }

            var kind: ShapeKind
            var pts: [CGPoint]
            var c1Pt: InkPoint? = nil
            var c2Pt: InkPoint? = nil

            switch sh.geometry {
            case .line(let start, let end, let c1, let c2, let endArrow, _):
                let s0 = transformPoint(rotatePoint(start, around: sh.origin, angle: sh.rotation), pageIdx: pIdx)
                let s1 = transformPoint(rotatePoint(end, around: sh.origin, angle: sh.rotation), pageIdx: pIdx)
                if let c1, let c2 {
                    kind = .curve
                    let mc1 = transformPoint(rotatePoint(c1, around: sh.origin, angle: sh.rotation), pageIdx: pIdx)
                    let mc2 = transformPoint(rotatePoint(c2, around: sh.origin, angle: sh.rotation), pageIdx: pIdx)
                    c1Pt = InkPoint(x: Double(mc1.x), y: Double(mc1.y), pressure: 0.5, altitude: .pi * 0.45, azimuth: 0, time: 0.05)
                    c2Pt = InkPoint(x: Double(mc2.x), y: Double(mc2.y), pressure: 0.5, altitude: .pi * 0.45, azimuth: 0, time: 0.1)
                    pts = [s0, s1]
                } else {
                    kind = endArrow ? .arrow : .line
                    pts = [s0, s1]
                }

            case .ellipse(let orig, let size):
                kind = .ellipse
                let cx = orig.x + size.width * 0.5
                let cy = orig.y + size.height * 0.5
                let rx = abs(size.width) * 0.5
                let ry = abs(size.height) * 0.5
                let steps = 48
                pts = (0...steps).map { i in
                    let ang = CGFloat(i) / CGFloat(steps) * .pi * 2
                    let raw = CGPoint(x: cx + cos(ang) * rx, y: cy + sin(ang) * ry)
                    return transformPoint(rotatePoint(raw, around: orig, angle: sh.rotation), pageIdx: pIdx)
                }

            case .polygon(let poly):
                guard poly.count >= 2 else { continue }
                var transformed = poly.map { transformPoint(rotatePoint($0, around: sh.origin, angle: sh.rotation), pageIdx: pIdx) }
                // Recognize common regular polygons vs straight line
                let uniqueCount = (transformed.count >= 2 && hypot(transformed.first!.x - transformed.last!.x, transformed.first!.y - transformed.last!.y) < 1.0)
                    ? transformed.count - 1 : transformed.count
                if uniqueCount == 2 {
                    kind = .line
                    transformed = [transformed[0], transformed[1]]
                } else {
                    if transformed.count >= 3 && hypot(transformed.first!.x - transformed.last!.x, transformed.first!.y - transformed.last!.y) > 0.5 {
                        transformed.append(transformed[0])
                    }
                    switch uniqueCount {
                    case 3: kind = .triangle
                    case 4: kind = .rectangle
                    case 5: kind = .pentagon
                    case 6: kind = .hexagon
                    default: kind = .rectangle
                    }
                }
                pts = transformed
            }

            for pt in pts { expandWB(pt) }
            let inkPts = pts.enumerated().map { idx, p in
                InkPoint(x: Double(p.x), y: Double(p.y), pressure: 0.5, altitude: .pi * 0.45, azimuth: 0, time: Double(idx) * 0.01)
            }
            var stroke = InkStroke(
                stackRank: stackCounter,
                id: UUID(),
                tool: .shape,
                colorHex: strokeHex,
                baseWidth: width,
                pressureSensitivity: 0,
                nibAngleDegrees: nil,
                tipSharpness: 0,
                velocityThinning: false,
                points: inkPts,
                createdAt: Date(),
                layerID: defaultLayerID,
                tiltShading: nil,
                minWidthFactor: nil,
                shapeKind: kind,
                shapeFilled: fillHex != nil ? true : nil,
                shapeFillColorHex: fillHex,
                shapeFillTool: fillHex != nil ? (fillAlpha ?? 1.0 < 0.85 ? .highlighter : .fountainPen) : nil,
                shapeFillOpacity: fillAlpha,
                shapeRoundedCorners: nil,
                shapeRotation: (kind == .ellipse && abs(sh.rotation) > 1e-4) ? Double(sh.rotation) : nil,
                curveControl1: c1Pt,
                curveControl2: c2Pt,
                lineStyle: lineStyle
            )
            if sh.tool == 2 {
                stroke.highlighterOpacity = BrushMath.clamp(Double(sh.strokeRGBA.3) / 255.0, 0.15, 0.85)
            }
            stackCounter += 1
            var arr = ink.strokes(for: pIdx)
            arr.append(stroke)
            ink.setStrokes(arr, for: pIdx)
        }

        // 3) Reconstruct per-owner text strings & rich BoxRun styles
        var liveNodesByOwner: [NTBEntityID: [TextCharNode]] = [:]
        for node in textChars where !removedChars.contains(node.id) {
            // Strip invisible Notability IME composition zero-width/sixth-em spaces (\u{2006}) if orphaned
            liveNodesByOwner[node.owner, default: []].append(node)
        }

        func buildStyledText(owner: NTBEntityID) -> (String, [BoxRun]?, Double, String, Bool, Bool, Bool)? {
            guard let nodes = liveNodesByOwner[owner], !nodes.isEmpty else { return nil }
            let text = String(nodes.map(\.scalar))
            let trimmedCheck = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedCheck.isEmpty else { return nil }

            struct CharStyle: Equatable {
                var fontName: String
                var fontSize: Double
                var colorHex: String
                var bold: Bool
                var italic: Bool
                var underline: Bool
                var strikethrough: Bool
            }

            let baseStyle = CharStyle(
                fontName: defaultFontName,
                fontSize: defaultFontSize,
                colorHex: "#1C1C1E",
                bold: false,
                italic: false,
                underline: false,
                strikethrough: false
            )
            var styles = [CharStyle](repeating: baseStyle, count: nodes.count)

            for sop in textStyleOps {
                let startIdx: Int? = sop.startLoc.flatMap { loc in
                    nodes.firstIndex(where: { $0.id == loc })
                        ?? nodes.firstIndex(where: { $0.id.site == loc.site && $0.id.seq == loc.seq && $0.id.index >= loc.index })
                }
                let endIdx: Int? = sop.endLoc.flatMap { loc in
                    if let exact = nodes.lastIndex(where: { $0.id == loc }) {
                        return sop.endAfter ? exact + 1 : exact
                    }
                    if let near = nodes.lastIndex(where: { $0.id.site == loc.site && $0.id.seq == loc.seq && $0.id.index <= loc.index }) {
                        return near + 1
                    }
                    return nil
                }
                guard startIdx != nil || endIdx != nil else { continue }
                let lo = max(0, min(nodes.count, startIdx ?? 0))
                let hi = max(lo, min(nodes.count, endIdx ?? nodes.count))
                guard lo < hi else { continue }
                for i in lo..<hi {
                    if let fs = sop.fontSize, fs >= 6, fs <= 144 { styles[i].fontSize = fs }
                    if let fn = sop.fontName, !fn.isEmpty { styles[i].fontName = fn }
                    if let c = sop.colorRGBA { styles[i].colorHex = NTBEncode.hex(r: c.0, g: c.1, b: c.2) }
                    if let b = sop.bold { styles[i].bold = b }
                    if let it = sop.italic { styles[i].italic = it }
                    if let ul = sop.underline { styles[i].underline = ul }
                    if let st = sop.strikethrough { styles[i].strikethrough = st }
                }
            }

            let primary = styles[0]
            let attr = NSMutableAttributedString()
            var i = 0
            while i < nodes.count {
                var j = i + 1
                while j < nodes.count && styles[j] == styles[i] { j += 1 }
                let seg = String(nodes[i..<j].map(\.scalar))
                let st = styles[i]
                let font = UIFont(name: st.fontName, size: CGFloat(st.fontSize))
                    ?? StrokeRenderer.annotationFont(size: CGFloat(st.fontSize), bold: st.bold, italic: st.italic)
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: UIColor(hex: st.colorHex)
                ]
                if st.underline { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                if st.strikethrough { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                attr.append(NSAttributedString(string: seg, attributes: attrs))
                i = j
            }
            let runs = BoxRun.capture(attr, base: CGFloat(primary.fontSize))
            return (text, runs, primary.fontSize, primary.colorHex, primary.bold, primary.italic, primary.underline)
        }

        // 4) Convert live blocks (Images, Text Boxes, Sticky Notes, Math Blocks)
        let sortedBlocks = blockOrder
            .filter { !deletedEntities.contains($0) }
            .compactMap { blocksByID[$0] }
            .sorted { $0.zIndex < $1.zIndex }

        for block in sortedBlocks {
            let pIdx = resolvePageIndex(block.pageID)
            let unrot = unrotateTopLeft(rotatedTopLeft: block.origin, size: block.size, rotationRadians: block.rotation)
            let mappedTL = transformPoint(unrot, pageIdx: pIdx)
            let xf: (scaleX: CGFloat, scaleY: CGFloat, insetX: CGFloat) = pIdx < pageTransforms.count ? pageTransforms[pIdx] : (1, 1, 0)
            let mappedW = block.size.width * xf.scaleX
            let mappedH = block.size.height * xf.scaleY
            expandWB(mappedTL)
            expandWB(CGPoint(x: mappedTL.x + mappedW, y: mappedTL.y + mappedH))

            if let hashHex = block.imageHashHex,
               let assetEntry = assetsByHash[hashHex],
               let uiImage = UIImage(data: assetEntry.data) {
                let imgID = UUID()
                highResImages.append((imgID, uiImage))
                let thumbBase64 = makeThumbnailBase64(for: uiImage)
                var normCrop: NormalizedCropRect? = nil
                if let cr = block.cropRect {
                    let refW = block.imageLogicalSize?.width ?? (uiImage.size.width * uiImage.scale)
                    let refH = block.imageLogicalSize?.height ?? (uiImage.size.height * uiImage.scale)
                    if refW > 1, refH > 1 {
                        let cand = NormalizedCropRect(
                            x: Double(cr.origin.x / refW),
                            y: Double(cr.origin.y / refH),
                            width: Double(cr.size.width / refW),
                            height: Double(cr.size.height / refH)
                        ).clamped()
                        if !cand.isFull { normCrop = cand }
                    }
                }
                let imgAnn = ImageAnnotation(
                    stackRank: stackCounter,
                    rotation: abs(block.rotation) > 1e-4 ? Double(block.rotation) : nil,
                    cropRect: normCrop,
                    id: imgID,
                    imageBase64: thumbBase64,
                    sourceImageFilename: nil, // populated when saved to store Media/
                    x: Double(mappedTL.x),
                    y: Double(mappedTL.y),
                    width: Double(mappedW),
                    height: Double(mappedH),
                    layerID: defaultLayerID
                )
                stackCounter += 1
                var arr = ink.images(for: pIdx)
                arr.append(imgAnn)
                ink.imagePages[String(pIdx)] = arr
                continue
            }

            // Text box / Sticky note / Math block
            let styled = buildStyledText(owner: block.id)
            let fallbackText = block.inlineString?.trimmingCharacters(in: .whitespacesAndNewlines)
            let finalText = styled?.0 ?? fallbackText ?? ""
            let isSticky = block.stickyColorRGBA != nil

            if !finalText.isEmpty || isSticky {
                var boxPaper: BoxPaper? = nil
                if let sc = block.stickyColorRGBA {
                    let stickyHex = NTBEncode.hex(r: sc.0, g: sc.1, b: sc.2)
                    let pat = (block.stickyLineSpacing ?? 0) > 0 ? "横线" : "空白"
                    boxPaper = BoxPaper(
                        color: stickyHex,
                        pattern: pat,
                        spacing: block.stickyLineSpacing ?? 24.0,
                        borderStyle: "圆角",
                        cornerRadius: 8
                    )
                }
                let textAnn = TextAnnotation(
                    stackRank: stackCounter,
                    rotation: abs(block.rotation) > 1e-4 ? Double(block.rotation) : nil,
                    id: UUID(),
                    text: finalText,
                    x: Double(mappedTL.x),
                    y: Double(mappedTL.y),
                    width: max(48, Double(mappedW)),
                    fontSize: styled?.2 ?? defaultFontSize,
                    colorHex: styled?.3 ?? "#1C1C1E",
                    bold: styled?.4 ?? false,
                    italic: styled?.5 == true ? true : nil,
                    underline: styled?.6 == true ? true : nil,
                    runs: styled?.1,
                    paper: boxPaper,
                    minimumHeight: max(28, Double(mappedH)),
                    layerID: defaultLayerID
                )
                stackCounter += 1
                var arr = ink.texts(for: pIdx)
                arr.append(textAnn)
                ink.textPages[String(pIdx)] = arr
            }
        }

        // 5) Main document-level text stream (not inside a positioned text box)
        if let mainStyled = buildStyledText(owner: docEntityID) {
            let trimmed = mainStyled.0.trimmingCharacters(in: .newlines)
            if !trimmed.isEmpty {
                // Count leading newlines to approximate vertical offset
                let leadingNewlines = mainStyled.0.prefix(while: { $0 == "\n" }).count
                let yOffset = 36.0 + Double(leadingNewlines) * max(18.0, paperLineSpacing * 0.72)
                let pageH = isWhiteboard ? 10000.0 : Double(pages.first?.height ?? docPageHeight)
                let targetPage = isWhiteboard ? 0 : min(max(0, Int(yOffset / max(200, pageH))), max(0, pages.count - 1))
                let localY = isWhiteboard ? yOffset : (yOffset - Double(targetPage) * pageH)
                let textAnn = TextAnnotation(
                    stackRank: stackCounter,
                    id: UUID(),
                    text: trimmed,
                    x: 36,
                    y: max(24, localY),
                    width: max(260, Double(docPageWidth) - 72),
                    fontSize: mainStyled.2,
                    colorHex: mainStyled.3,
                    bold: mainStyled.4,
                    italic: mainStyled.5 ? true : nil,
                    underline: mainStyled.6 ? true : nil,
                    runs: nil,
                    layerID: defaultLayerID
                )
                stackCounter += 1
                var arr = ink.texts(for: targetPage)
                arr.append(textAnn)
                ink.textPages[String(targetPage)] = arr
            }
        }

        // 6) Extract embedded audio recordings (`assets/<sha512>.mp4` -> `<startTimestamp>.m4a`)
        var audioFiles: [(name: String, data: Data)] = []
        var usedAudioTimestamps = Set<Int64>()
        for (idx, audio) in audios.enumerated() {
            guard let entry = assetsByHash[audio.hashHex] else { continue }
            var tsSec = audio.startMs > 1_000_000_000_000
                ? Int64(audio.startMs / 1000)
                : Int64(Date().timeIntervalSince1970) + Int64(idx)
            while usedAudioTimestamps.contains(tsSec) { tsSec += 1 }
            usedAudioTimestamps.insert(tsSec)
            audioFiles.append((name: "\(tsSec).m4a", data: entry.data))
        }
        // Fallback: if any .mp4/.m4a exists in assets/ that wasn't referenced by an op
        if audioFiles.isEmpty {
            let baseTS = Int64(Date().timeIntervalSince1970)
            for (idx, (path, blob)) in entries.sorted(by: { $0.key < $1.key }).enumerated()
            where path.lowercased().hasPrefix("assets/") && (path.lowercased().hasSuffix(".mp4") || path.lowercased().hasSuffix(".m4a")) {
                audioFiles.append((name: "\(baseTS + Int64(idx)).m4a", data: blob))
            }
        }

        if isWhiteboard && !wbBounds.isNull && !wbBounds.isEmpty {
            ink.lastEditedWorldRect = wbBounds.insetBy(dx: -48, dy: -48)
        }

        return ImportedNTBResult(
            title: docTitle,
            isWhiteboard: isWhiteboard,
            isNotebook: !isWhiteboard && !hasAnyPDFBackground,
            paperStyle: paperStyle,
            ink: ink,
            pdfData: isWhiteboard ? nil : assembledPDFData,
            pageCount: isWhiteboard ? 1 : max(1, pages.count),
            highResImages: highResImages,
            audioFiles: audioFiles
        )
    }

    // MARK: - Path Stream Decoder (`qT`/`BT`, f16 & f32, Attributed & Unattributed)

    private static func decodeInkPath(_ data: Data, origin: CGPoint, scale: CGPoint, rotation: CGFloat) -> [DecodedSubpath] {
        guard data.count >= 4 else { return [] }
        let bytes = [UInt8](data)
        let headerByte = bytes[0]
        let precision = headerByte & 0x07 // 0 = f16, 1 = f32
        guard precision == 0 || precision == 1 else { return [] }
        let elemCount = Int(UInt16(bytes[1]) | (UInt16(bytes[2]) << 8))
        guard elemCount > 0 else { return [] }
        let scalarSize = precision == 0 ? 2 : 4

        func readScalar(_ offset: Int) -> CGFloat? {
            guard offset >= 0, offset + scalarSize <= bytes.count else { return nil }
            if precision == 0 {
                let raw = UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
                let f = NTBEncode.f16ToF32(raw)
                return f.isFinite ? CGFloat(f) : nil
            } else {
                let raw = UInt32(bytes[offset])
                    | (UInt32(bytes[offset + 1]) << 8)
                    | (UInt32(bytes[offset + 2]) << 16)
                    | (UInt32(bytes[offset + 3]) << 24)
                let f = Float(bitPattern: raw)
                return f.isFinite ? CGFloat(f) : nil
            }
        }

        func readHalf(_ offset: Int) -> Double {
            guard offset >= 0, offset + 2 <= bytes.count else { return 1.0 }
            let raw = UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
            let f = NTBEncode.f16ToF32(raw)
            return f.isFinite ? Double(f) : 1.0
        }

        func mapRel(_ rx: CGFloat, _ ry: CGFloat) -> CGPoint {
            let p = CGPoint(x: origin.x + rx * scale.x, y: origin.y + ry * scale.y)
            return abs(rotation) > 1e-5 ? rotatePoint(p, around: origin, angle: rotation) : p
        }

        var cursor = 3
        var subpaths: [DecodedSubpath] = []
        var curPts: [CGPoint] = []
        var curPressures: [Double] = []
        var curWidths: [Double] = []
        var curOpacities: [Double] = []
        var lastWidthFactor = 1.0
        var lastPressure = 0.5
        var lastOpacity = 1.0

        func flushSubpath(keepSingle: Bool) {
            if curPts.count >= 2 || (keepSingle && curPts.count == 1) {
                subpaths.append(DecodedSubpath(
                    points: curPts,
                    pressures: curPressures,
                    widthFactors: curWidths,
                    opacities: curOpacities
                ))
            }
            curPts.removeAll(keepingCapacity: true)
            curPressures.removeAll(keepingCapacity: true)
            curWidths.removeAll(keepingCapacity: true)
            curOpacities.removeAll(keepingCapacity: true)
        }

        for elemIdx in 0..<elemCount {
            guard cursor < bytes.count else { break }
            let cmd = bytes[cursor]
            cursor += 1

            let coordPairs: Int
            switch cmd {
            case 0, 4: coordPairs = 3 // cubic (c1, c2, end)
            case 1, 5: coordPairs = 2 // quad (c1, end)
            case 2, 6, 3, 7: coordPairs = 1 // line or moveto
            default:
                flushSubpath(keepSingle: elemCount == 1)
                return subpaths
            }
            let attributed = (cmd <= 3)
            let coordBytes = coordPairs * 2 * scalarSize
            guard cursor + coordBytes <= bytes.count else { break }

            var pts: [CGPoint] = []
            pts.reserveCapacity(coordPairs)
            var valid = true
            for k in 0..<coordPairs {
                let off = cursor + k * 2 * scalarSize
                guard let rx = readScalar(off), let ry = readScalar(off + scalarSize) else {
                    valid = false; break
                }
                pts.append(mapRel(rx, ry))
            }
            cursor += coordBytes
            guard valid else { break }

            var wf = lastWidthFactor
            var pr = lastPressure
            var op = lastOpacity
            if attributed {
                guard cursor + 6 <= bytes.count else { break }
                // 6-byte tail: [f16 pressure/force, f16 fractionalWidth, u8 opacity/alt, u8 az]
                let h0 = readHalf(cursor)
                let h1 = readHalf(cursor + 2)
                let b4 = bytes[cursor + 4]
                pr = BrushMath.clamp(h0 > 0 ? h0 : 0.5, 0.05, 1.5)
                wf = BrushMath.clamp(h1 > 0 ? h1 : 1.0, 0.1, 2.5)
                op = b4 > 0 ? Double(b4) / 255.0 : 1.0
                cursor += 6
            }

            switch cmd {
            case 3, 7: // MoveTo
                if !curPts.isEmpty {
                    flushSubpath(keepSingle: false)
                }
                let startPt = (elemIdx == 0) ? origin : pts[0]
                curPts.append(startPt)
                curPressures.append(pr)
                curWidths.append(wf)
                curOpacities.append(op)

            case 2, 6: // LineTo
                if curPts.isEmpty {
                    curPts.append(origin)
                    curPressures.append(pr)
                    curWidths.append(wf)
                    curOpacities.append(op)
                }
                curPts.append(pts[0])
                curPressures.append(pr)
                curWidths.append(wf)
                curOpacities.append(op)

            case 1, 5: // QuadTo (c1, end)
                let p0 = curPts.last ?? origin
                if curPts.isEmpty {
                    curPts.append(p0)
                    curPressures.append(lastPressure)
                    curWidths.append(lastWidthFactor)
                    curOpacities.append(lastOpacity)
                }
                let c1 = pts[0], p2 = pts[1]
                let segLen = hypot(c1.x - p0.x, c1.y - p0.y) + hypot(p2.x - c1.x, p2.y - c1.y)
                let steps = max(2, min(10, Int(ceil(segLen / 4.5))))
                for s in 1...steps {
                    let t = CGFloat(s) / CGFloat(steps)
                    let u = 1 - t
                    let qx = u * u * p0.x + 2 * u * t * c1.x + t * t * p2.x
                    let qy = u * u * p0.y + 2 * u * t * c1.y + t * t * p2.y
                    let frac = Double(t)
                    curPts.append(CGPoint(x: qx, y: qy))
                    curPressures.append(lastPressure + (pr - lastPressure) * frac)
                    curWidths.append(lastWidthFactor + (wf - lastWidthFactor) * frac)
                    curOpacities.append(lastOpacity + (op - lastOpacity) * frac)
                }

            case 0, 4: // CubicTo (c1, c2, end)
                let p0 = curPts.last ?? origin
                if curPts.isEmpty {
                    curPts.append(p0)
                    curPressures.append(lastPressure)
                    curWidths.append(lastWidthFactor)
                    curOpacities.append(lastOpacity)
                }
                let c1 = pts[0], c2 = pts[1], p3 = pts[2]
                let segLen = hypot(c1.x - p0.x, c1.y - p0.y) + hypot(c2.x - c1.x, c2.y - c1.y) + hypot(p3.x - c2.x, p3.y - c2.y)
                let steps = max(2, min(12, Int(ceil(segLen / 4.5))))
                for s in 1...steps {
                    let t = CGFloat(s) / CGFloat(steps)
                    let u = 1 - t
                    let u2 = u * u, t2 = t * t
                    let bx = u2 * u * p0.x + 3 * u2 * t * c1.x + 3 * u * t2 * c2.x + t2 * t * p3.x
                    let by = u2 * u * p0.y + 3 * u2 * t * c1.y + 3 * u * t2 * c2.y + t2 * t * p3.y
                    let frac = Double(t)
                    curPts.append(CGPoint(x: bx, y: by))
                    curPressures.append(lastPressure + (pr - lastPressure) * frac)
                    curWidths.append(lastWidthFactor + (wf - lastWidthFactor) * frac)
                    curOpacities.append(lastOpacity + (op - lastOpacity) * frac)
                }

            default:
                break
            }

            lastWidthFactor = wf
            lastPressure = pr
            lastOpacity = op
        }

        flushSubpath(keepSingle: elemCount == 1)
        return subpaths
    }

    // MARK: - Shape & Geometry Helpers

    private static func parseShapeGeometry(_ r: NTBFlatBufferReader, defType: UInt8, defTbl: Int, origin: CGPoint) -> DecodedShapeGeometry? {
        guard let df = r.vtableFields(at: defTbl) else { return nil }
        switch defType {
        case 1: // DEF_LINE
            let startDelta = r.pairField(defTbl, df, 0) ?? .zero
            guard let endDelta = r.pairField(defTbl, df, 3) else { return nil }
            let start = CGPoint(x: origin.x + startDelta.x, y: origin.y + startDelta.y)
            let end = CGPoint(x: origin.x + endDelta.x, y: origin.y + endDelta.y)
            if let ctrl1Delta = r.pairField(defTbl, df, 1) {
                let c1 = CGPoint(x: origin.x + ctrl1Delta.x, y: origin.y + ctrl1Delta.y)
                if let ctrl2Delta = r.pairField(defTbl, df, 2) {
                    let c2 = CGPoint(x: origin.x + ctrl2Delta.x, y: origin.y + ctrl2Delta.y)
                    return .line(start: start, end: end, c1: c1, c2: c2, endArrow: false, startArrow: false)
                } else {
                    // Elevate quadratic control point to cubic (c1, c2)
                    let cc1 = CGPoint(x: start.x + (c1.x - start.x) * (2.0 / 3.0), y: start.y + (c1.y - start.y) * (2.0 / 3.0))
                    let cc2 = CGPoint(x: end.x + (c1.x - end.x) * (2.0 / 3.0), y: end.y + (c1.y - end.y) * (2.0 / 3.0))
                    return .line(start: start, end: end, c1: cc1, c2: cc2, endArrow: false, startArrow: false)
                }
            }
            return .line(start: start, end: end, c1: nil, c2: nil, endArrow: false, startArrow: false)

        case 2: // DEF_POLYGON
            guard let rel = r.pointVector(defTbl, df, 0), !rel.isEmpty else { return nil }
            let absPts = rel.map { CGPoint(x: origin.x + $0.x, y: origin.y + $0.y) }
            return .polygon(absPts)

        case 3: // DEF_NORMAL (Ellipse)
            guard let sz = r.pairField(defTbl, df, 1), abs(sz.x) > 0.5, abs(sz.y) > 0.5 else { return nil }
            return .ellipse(origin: origin, size: CGSize(width: sz.x, height: sz.y))

        default:
            return nil
        }
    }

    private static func shiftShapeGeometry(_ geom: DecodedShapeGeometry, dx: CGFloat, dy: CGFloat) -> DecodedShapeGeometry {
        switch geom {
        case .line(let s, let e, let c1, let c2, let ea, let sa):
            return .line(
                start: CGPoint(x: s.x + dx, y: s.y + dy),
                end: CGPoint(x: e.x + dx, y: e.y + dy),
                c1: c1.map { CGPoint(x: $0.x + dx, y: $0.y + dy) },
                c2: c2.map { CGPoint(x: $0.x + dx, y: $0.y + dy) },
                endArrow: ea,
                startArrow: sa
            )
        case .polygon(let pts):
            return .polygon(pts.map { CGPoint(x: $0.x + dx, y: $0.y + dy) })
        case .ellipse(let o, let sz):
            return .ellipse(origin: CGPoint(x: o.x + dx, y: o.y + dy), size: sz)
        }
    }

    private static func rotatePoint(_ pt: CGPoint, around origin: CGPoint, angle: CGFloat) -> CGPoint {
        guard abs(angle) > 1e-5 else { return pt }
        let c = cos(angle), s = sin(angle)
        let dx = pt.x - origin.x, dy = pt.y - origin.y
        return CGPoint(x: origin.x + dx * c - dy * s, y: origin.y + dx * s + dy * c)
    }

    /// NTB stores the visible top-left corner after rotation; recover unrotated top-left for center-rotated UI.
    private static func unrotateTopLeft(rotatedTopLeft: CGPoint, size: CGSize, rotationRadians: CGFloat) -> CGPoint {
        guard abs(rotationRadians) > 1e-5 else { return rotatedTopLeft }
        let hw = size.width * 0.5
        let hh = size.height * 0.5
        let c = cos(rotationRadians), s = sin(rotationRadians)
        return CGPoint(
            x: rotatedTopLeft.x - hw + hw * c - hh * s,
            y: rotatedTopLeft.y - hh + hw * s + hh * c
        )
    }

    /// Inverse of `unrotateTopLeft`: convert center-rotated unrotated top-left into NTB rotated top-left.
    private static func rotatedTopLeft(unrotatedTopLeft: CGPoint, size: CGSize, rotationRadians: CGFloat) -> CGPoint {
        guard abs(rotationRadians) > 1e-5 else { return unrotatedTopLeft }
        let hw = size.width * 0.5
        let hh = size.height * 0.5
        let c = cos(rotationRadians), s = sin(rotationRadians)
        return CGPoint(
            x: unrotatedTopLeft.x + hw - hw * c + hh * s,
            y: unrotatedTopLeft.y + hh - hw * s - hh * c
        )
    }

    private static func makeThumbnailBase64(for image: UIImage) -> String {
        let maxSide: CGFloat = 1400
        let w = image.size.width * image.scale
        let h = image.size.height * image.scale
        let scale = min(1.0, maxSide / max(w, h, 1))
        let target: UIImage
        if scale < 1.0 || image.imageOrientation != .up {
            let sz = CGSize(width: max(1, floor(w * scale)), height: max(1, floor(h * scale)))
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1
            fmt.opaque = false
            target = UIGraphicsImageRenderer(size: sz, format: fmt).image { _ in
                image.draw(in: CGRect(origin: .zero, size: sz))
            }
        } else {
            target = image
        }
        let data = target.jpegData(compressionQuality: 0.88) ?? target.pngData() ?? Data()
        return data.base64EncodedString()
    }

    // MARK: - Public Export API (`.ntb` Builder)

    static func exportNTBFile(
        item: LibraryItem,
        ink: DocumentInkData,
        store: DocumentStore,
        includeNotes: Bool = true,
        includeTape: Bool = true,
        includeBackground: Bool = true,
        includeAudio: Bool = true,
        pages selectedPages: [Int]? = nil,
        progress: ((Double, String) -> Void)? = nil
    ) throws -> URL {
        progress?(0.06, L10n("正在准备 Notability (.ntb) 导出数据..."))
        let pdfData: Data? = (!item.isWhiteboard && includeBackground)
            ? (try? Data(contentsOf: store.pdfURL(for: item)))
            : nil
        let audioURLs = includeAudio ? store.audioRecordingFiles(for: item) : []
        let ntbData = try buildNTBData(
            item: item,
            ink: ink,
            store: store,
            pdfData: pdfData,
            audioURLs: audioURLs,
            includeNotes: includeNotes,
            includeTape: includeTape,
            includeBackground: includeBackground,
            selectedPages: selectedPages,
            progress: progress
        )
        let fileName = "\(MarkArchiveService.safeFilename(item.title)).ntb"
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("ntb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        let fileURL = dest.appendingPathComponent(fileName)
        try ntbData.write(to: fileURL, options: .atomic)
        progress?(1.0, L10n(".ntb 文件导出完成"))
        return fileURL
    }

    static func buildNTBData(
        item: LibraryItem,
        ink: DocumentInkData,
        store: DocumentStore? = nil,
        pdfData: Data?,
        audioURLs: [URL] = [],
        includeNotes: Bool = true,
        includeTape: Bool = true,
        includeBackground: Bool = true,
        selectedPages: [Int]? = nil,
        progress: ((Double, String) -> Void)? = nil
    ) throws -> Data {
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000.0)
        var nextSeq: UInt32 = 0
        func nextEntity() -> NTBEntityID {
            let id = NTBEntityID(site: 0, seq: nextSeq)
            nextSeq += 1
            return id
        }
        var nextAssetSeq: UInt32 = 1
        var registeredAssets: Set<String> = []
        var assetBlobs: [(path: String, data: Data)] = []
        var opBuffers: [(opPos: Int, bytes: [UInt8])] = []

        func registerAsset(data: Data, ext: String) -> ([UInt8], String) {
            let hash = NTBEncode.sha512(data)
            let hex = NTBEncode.hexString(hash)
            if registeredAssets.insert(hex).inserted {
                let assetID = NTBEntityID(site: 0xFFFF, seq: nextAssetSeq)
                nextAssetSeq += 1
                opBuffers.append(buildCreateAssetOp(entity: assetID, tsMs: nowMs, hash: hash))
                assetBlobs.append((path: "assets/\(hex).\(ext)", data: data))
            }
            return (hash, hex)
        }

        // Determine page list and whether source PDF has genuine visual content (vs blank template PDF)
        let pageIndices: [Int]
        if item.isWhiteboard {
            pageIndices = [0]
        } else if let sel = selectedPages, !sel.isEmpty {
            pageIndices = sel.sorted()
        } else {
            pageIndices = Array(0..<max(1, item.pageCount))
        }

        var exportPDFBytes: Data? = nil
        var pdfCropBoxes: [(Float, Float)] = []
        if !item.isWhiteboard, includeBackground, let rawPDF = pdfData, let srcDoc = PDFDocument(data: rawPDF), srcDoc.pageCount > 0 {
            let subDoc: PDFDocument
            if pageIndices.count == srcDoc.pageCount && pageIndices == Array(0..<srcDoc.pageCount) {
                subDoc = srcDoc
            } else {
                subDoc = PDFDocument()
                for (outIdx, srcIdx) in pageIndices.enumerated() where srcIdx >= 0 && srcIdx < srcDoc.pageCount {
                    if let pg = srcDoc.page(at: srcIdx) {
                        subDoc.insert(pg, at: outIdx)
                    }
                }
            }
            if subDoc.pageCount > 0, let rep = subDoc.dataRepresentation() {
                // Only embed PDF asset if the note actually has non-blank PDF content (imported PDF or custom graphics);
                // pure blank template notes use Notability's native paper cleanly.
                let hasRealPDFContent = pdfHasNonBlankContent(subDoc)
                if hasRealPDFContent {
                    exportPDFBytes = repairDegeneratePDFBoxes(rep)
                    for i in 0..<subDoc.pageCount {
                        let b = subDoc.page(at: i)?.bounds(for: .cropBox).size ?? CGSize(width: 595.28, height: 841.89)
                        pdfCropBoxes.append((Float(max(50, b.width)), Float(max(50, b.height))))
                    }
                }
            }
        }

        let docStyle = ink.documentPaperStyle
        let defaultDims = docStyle.pageDimensions
        let setupW = Float(pdfCropBoxes.first?.0 ?? Float(defaultDims.width))
        let setupH = Float(pdfCropBoxes.first?.1 ?? Float(defaultDims.height))
        let localeStr: String = {
            switch AppLanguageManager.shared.resolvedLanguageCode {
            case "en": return "en_US"
            case "zh-Hant": return "zh_TW"
            default: return "zh_CN"
            }
        }()

        // 1) DocumentSetup (pt=1)
        let setupID = nextEntity()
        opBuffers.append(buildDocumentSetupOp(
            entity: setupID,
            tsMs: nowMs,
            title: item.title.isEmpty ? L10n("未命名笔记") : item.title,
            locale: localeStr,
            isWhiteboard: item.isWhiteboard,
            pageWidth: setupW,
            pageHeight: setupH,
            paperStyle: includeBackground ? docStyle : PaperStyle(template: .none)
        ))

        // 2) CreatePage (pt=3) (+ CreateAsset pt=2 for PDF if present)
        progress?(0.18, L10n("正在构建页面与背景资源..."))
        var pageSeqIDs: [NTBSeqID] = []
        var pageXForms: [(scaleX: CGFloat, scaleY: CGFloat, insetX: CGFloat)] = []

        if item.isWhiteboard {
            let pageEnt = nextEntity()
            let pid = NTBSeqID(site: pageEnt.site, seq: pageEnt.seq, index: 0)
            pageSeqIDs.append(pid)
            pageXForms.append((1, 1, 0))
            opBuffers.append(buildCreatePageOp(
                entity: pageEnt,
                tsMs: nowMs,
                prev: nil,
                width: setupW,
                height: setupH,
                pageCount: 1,
                isWhiteboard: true,
                pdfHash: nil,
                pdfSize: 0,
                cropBoxes: []
            ))
        } else if let pdfBytes = exportPDFBytes, !pdfCropBoxes.isEmpty {
            let (pdfHash, _) = registerAsset(data: pdfBytes, ext: "pdf")
            let pageEnt = nextEntity()
            let count = UInt32(pdfCropBoxes.count)
            opBuffers.append(buildCreatePageOp(
                entity: pageEnt,
                tsMs: nowMs,
                prev: nil,
                width: Float(noteNormalizedPDFWidth),
                height: Float(noteNormalizedPDFWidth) * pdfCropBoxes[0].1 / max(1, pdfCropBoxes[0].0),
                pageCount: count,
                isWhiteboard: false,
                pdfHash: pdfHash,
                pdfSize: UInt32(pdfBytes.count),
                cropBoxes: pdfCropBoxes
            ))
            for i in 0..<pdfCropBoxes.count {
                pageSeqIDs.append(NTBSeqID(site: pageEnt.site, seq: pageEnt.seq, index: UInt32(i)))
                let bw = CGFloat(pdfCropBoxes[i].0)
                let bh = CGFloat(pdfCropBoxes[i].1)
                let ntbW = noteNormalizedPDFWidth
                let ntbH = ntbW * (bh / max(1, bw))
                pageXForms.append((ntbW / max(1, bw), ntbH / max(1, bh), 0))
            }
        } else {
            let pageEnt = nextEntity()
            let count = UInt32(max(1, pageIndices.count))
            opBuffers.append(buildCreatePageOp(
                entity: pageEnt,
                tsMs: nowMs,
                prev: nil,
                width: setupW,
                height: setupH,
                pageCount: count,
                isWhiteboard: false,
                pdfHash: nil,
                pdfSize: 0,
                cropBoxes: []
            ))
            let inset = CGFloat(setupW) * ntbContentInsetRatio
            for i in 0..<Int(count) {
                pageSeqIDs.append(NTBSeqID(site: pageEnt.site, seq: pageEnt.seq, index: UInt32(i)))
                pageXForms.append((1, 1, inset))
            }
        }

        // Visible layer filter
        let visibleLayerIDs = Set(ink.layers.filter(\.visible).map(\.id))
        let firstLayerID = ink.layers.first?.id
        func isVisible(_ layerID: UUID?) -> Bool {
            let resolved = layerID ?? firstLayerID
            guard let resolved else { return true }
            return visibleLayerIDs.contains(resolved)
        }

        // 3) Emit strokes, shapes, PDF markups, images, text boxes, and tapes per page
        for (outIdx, srcPageIdx) in pageIndices.enumerated() {
            guard outIdx < pageSeqIDs.count else { break }
            let frac = 0.22 + 0.56 * Double(outIdx) / Double(max(1, pageIndices.count))
            progress?(frac, L10nFormat("正在转换第 %d/%d 页矢量笔迹与元素...", outIdx + 1, pageIndices.count))

            let pid = pageSeqIDs[outIdx]
            let xf = pageXForms[outIdx]
            let wScale = Double((xf.scaleX + xf.scaleY) * 0.5)
            func mapPt(_ p: CGPoint) -> CGPoint {
                CGPoint(x: p.x * xf.scaleX + xf.insetX, y: p.y * xf.scaleY)
            }

            let content = ink.content(for: srcPageIdx)

            if includeNotes {
                // 3a) PDF Native Text Markups -> highlighter strokes / crisp underline & strikethrough shapes
                for markup in content.pdfMarkups where isVisible(markup.layerID) {
                    let styles = markup.effectiveStyles
                    let rgba = NTBEncode.rgba(markup.colorHex, alphaOverride: 0x6B)
                    let solidRGBA = NTBEncode.rgba(markup.colorHex, alphaOverride: 0xFF)
                    for rect in markup.rects where rect.width > 1 && rect.height > 1 {
                        if styles.contains(.highlight) {
                            let p0 = mapPt(CGPoint(x: rect.minX, y: rect.midY))
                            let p1 = mapPt(CGPoint(x: rect.maxX, y: rect.midY))
                            let hw = max(2.0, Float(rect.height * xf.scaleY * 0.5))
                            opBuffers.append(buildCreateInkOp(
                                entity: nextEntity(),
                                tsMs: nowMs,
                                startTsMs: nil,
                                page: pid,
                                points: [p0, p1],
                                widths: [1, 1],
                                pressures: [1, 1],
                                width: hw,
                                rgba: rgba,
                                tool: 2,
                                lineStyle: 1,
                                durationMs: nil,
                                smooth: false
                            ))
                        }
                        if styles.contains(.underline) {
                            let p0 = mapPt(CGPoint(x: rect.minX, y: rect.maxY - 1.0))
                            let p1 = mapPt(CGPoint(x: rect.maxX, y: rect.maxY - 1.0))
                            opBuffers.append(buildCreateShapeLineOp(
                                entity: nextEntity(), tsMs: nowMs, page: pid,
                                start: p0, end: p1, c1: nil, c2: nil,
                                rgba: solidRGBA, borderWidth: max(0.8, Float(1.2 * wScale)), lineStyle: 1
                            ))
                        }
                        if styles.contains(.strikethrough) {
                            let p0 = mapPt(CGPoint(x: rect.minX, y: rect.midY))
                            let p1 = mapPt(CGPoint(x: rect.maxX, y: rect.midY))
                            opBuffers.append(buildCreateShapeLineOp(
                                entity: nextEntity(), tsMs: nowMs, page: pid,
                                start: p0, end: p1, c1: nil, c2: nil,
                                rgba: solidRGBA, borderWidth: max(0.8, Float(1.2 * wScale)), lineStyle: 1
                            ))
                        }
                    }
                }

                // 3b) Images -> CreateAsset + CreateBlock (kind = 1)
                for img in content.images where isVisible(img.layerID) {
                    var rawBytes: Data? = nil
                    if let store, let hrURL = store.highResImageURL(for: img, in: item) {
                        rawBytes = try? Data(contentsOf: hrURL)
                    }
                    if rawBytes == nil {
                        rawBytes = Data(base64Encoded: img.imageBase64)
                    }
                    guard let bytes = rawBytes, !bytes.isEmpty else { continue }
                    let (ext, mime) = sniffImageAsset(bytes)
                    let (hash, _) = registerAsset(data: bytes, ext: ext)
                    let dims = sniffImageDims(bytes) ?? (Float(max(1, img.width)), Float(max(1, img.height)))
                    let rot = CGFloat(img.rotation ?? 0)
                    let unrotTL = mapPt(CGPoint(x: img.x, y: img.y))
                    let mappedSize = CGSize(width: CGFloat(img.width) * xf.scaleX, height: CGFloat(img.height) * xf.scaleY)
                    let rotTL = rotatedTopLeft(unrotatedTopLeft: unrotTL, size: mappedSize, rotationRadians: rot)
                    var crop: [Float]? = nil
                    if let cr = img.cropRect, !cr.isFull {
                        crop = [
                            Float(cr.x) * dims.0,
                            Float(cr.y) * dims.1,
                            Float(cr.width) * dims.0,
                            Float(cr.height) * dims.1
                        ]
                    }
                    opBuffers.append(buildCreateImageBlockOp(
                        entity: nextEntity(),
                        tsMs: nowMs,
                        page: pid,
                        origin: rotTL,
                        size: mappedSize,
                        rotation: Float(rot),
                        hash: hash,
                        fileName: "media.\(ext)",
                        mime: mime,
                        byteSize: UInt32(bytes.count),
                        intrinsicDims: dims,
                        crop: crop
                    ))
                }

                // 3c) Strokes & Shapes
                for stroke in content.strokes where isVisible(stroke.layerID) {
                    guard !stroke.points.isEmpty else { continue }
                    let mappedPts = stroke.points.map { mapPt($0.cgPoint) }

                    // Fill-only multi-stroke region or closed freehand fill -> borderless filled polygon underneath
                    if stroke.shapeKind == nil && (stroke.isFillOnlyRegion == true || stroke.shapeFilled == true) && mappedPts.count >= 3 {
                        let fillAlphaByte = UInt8(max(15, min(255, Int((stroke.effectiveFillOpacity * 255.0).rounded()))))
                        let fillRGBA = NTBEncode.rgba(stroke.effectiveFillColorHex, alphaOverride: fillAlphaByte)
                        let simplified = downsamplePolygon(mappedPts, maxCount: 160)
                        opBuffers.append(buildCreateShapePolygonOp(
                            entity: nextEntity(), tsMs: nowMs, page: pid,
                            points: simplified, rotation: 0,
                            strokeRGBA: fillRGBA, fillRGBA: fillRGBA, borderWidth: 0, lineStyle: 1
                        ))
                        if stroke.isFillOnlyRegion == true { continue }
                    }

                    // Geometric shapes & connectors
                    if let kind = stroke.shapeKind {
                        let sRGBA = NTBEncode.rgba(stroke.colorHex, alphaOverride: stroke.tool == .highlighter ? 0x6B : 0xFF)
                        let fillRGBA: [UInt8]? = (stroke.shapeFilled == true)
                            ? NTBEncode.rgba(stroke.effectiveFillColorHex, alphaOverride: UInt8(max(20, min(255, Int((stroke.effectiveFillOpacity * 255.0).rounded())))))
                            : nil
                        let borderW = max(0.5, Float(stroke.baseWidth * wScale))
                        let lStyle: UInt8 = {
                            switch stroke.lineStyle {
                            case .dashed: return 2
                            case .dotted: return 3
                            default: return 1
                            }
                        }()

                        switch kind {
                        case .arrow:
                            if let p0 = mappedPts.first, let p1 = mappedPts.last {
                                opBuffers.append(buildCreateConnectorOp(
                                    entity: nextEntity(), tsMs: nowMs, page: pid,
                                    start: p0, end: p1,
                                    rgba: sRGBA, width: borderW, lineStyle: lStyle, endArrow: true
                                ))
                            }

                        case .line:
                            if let p0 = mappedPts.first, let p1 = mappedPts.last {
                                opBuffers.append(buildCreateShapeLineOp(
                                    entity: nextEntity(), tsMs: nowMs, page: pid,
                                    start: p0, end: p1, c1: nil, c2: nil,
                                    rgba: sRGBA, borderWidth: borderW, lineStyle: lStyle
                                ))
                            }

                        case .curve:
                            if let p0 = mappedPts.first, let p1 = mappedPts.last {
                                let c1 = stroke.curveControl1.map { mapPt($0.cgPoint) }
                                let c2 = stroke.curveControl2.map { mapPt($0.cgPoint) }
                                opBuffers.append(buildCreateShapeLineOp(
                                    entity: nextEntity(), tsMs: nowMs, page: pid,
                                    start: p0, end: p1, c1: c1, c2: c2,
                                    rgba: sRGBA, borderWidth: borderW, lineStyle: lStyle
                                ))
                            }

                        case .ellipse:
                            let box = boundingBox(of: mappedPts)
                            if box.width > 1 && box.height > 1 {
                                opBuffers.append(buildCreateShapeEllipseOp(
                                    entity: nextEntity(), tsMs: nowMs, page: pid,
                                    rect: box, rotation: Float(stroke.shapeRotation ?? 0),
                                    strokeRGBA: sRGBA, fillRGBA: fillRGBA, borderWidth: borderW, lineStyle: lStyle
                                ))
                            }

                        case .rectangle, .triangle, .pentagon, .hexagon:
                            var verts = mappedPts
                            if verts.count > 2, hypot(verts.first!.x - verts.last!.x, verts.first!.y - verts.last!.y) < 0.8 {
                                verts.removeLast()
                            }
                            if verts.count >= 3 {
                                opBuffers.append(buildCreateShapePolygonOp(
                                    entity: nextEntity(), tsMs: nowMs, page: pid,
                                    points: verts, rotation: 0,
                                    strokeRGBA: sRGBA, fillRGBA: fillRGBA, borderWidth: borderW, lineStyle: lStyle
                                ))
                            }
                        }
                        continue
                    }

                    // Freehand ink stroke -> CreateInk (pt=15)
                    let toolCode: UInt8
                    let widthVal: Float
                    let rgba: [UInt8]
                    let lStyle: UInt8
                    switch stroke.lineStyle {
                    case .dashed: lStyle = 2
                    case .dotted: lStyle = 3
                    case .uniform: lStyle = 1
                    case .variable, .none:
                        lStyle = (stroke.tool == .ballpoint || stroke.tool == .pencil || stroke.tool == .highlighter) ? 1 : 0
                    }

                    switch stroke.tool {
                    case .pencil:
                        toolCode = 1
                        widthVal = max(0.5, Float(stroke.baseWidth * wScale / (ntbPencilWidthScale * 1.45)))
                        rgba = NTBEncode.rgba(stroke.colorHex, alphaOverride: 0xFF)
                    case .highlighter:
                        toolCode = 2
                        widthVal = max(1.0, Float(stroke.baseWidth * wScale * 0.5))
                        rgba = NTBEncode.rgba(stroke.colorHex, alphaOverride: 0x6B)
                    default:
                        toolCode = 0
                        widthVal = max(0.4, Float(stroke.baseWidth * wScale / 1.15))
                        rgba = NTBEncode.rgba(stroke.colorHex, alphaOverride: 0xFF)
                    }

                    // Extract per-point width multipliers & pressures
                    var widthFactors = [Double]()
                    var pressures = [Double]()
                    if let spine = stroke.bakedSpine, spine.count >= 2, lStyle == 0 {
                        let base = max(0.2, stroke.baseWidth)
                        let sPts = spine.map { mapPt(CGPoint(x: $0.x, y: $0.y)) }
                        let sWF = spine.map { BrushMath.clamp($0.w / base, 0.25, 1.8) }
                        let sPR = spine.map { BrushMath.clamp($0.w / base * 0.7, 0.15, 1.0) }
                        let strokeStartMs = UInt64((stroke.writtenAt ?? stroke.createdAt).timeIntervalSince1970 * 1000.0)
                        let durMs = UInt32(max(20, min(600_000, Int(((stroke.points.last?.time ?? 0.15) * 1000.0).rounded()))))
                        opBuffers.append(buildCreateInkOp(
                            entity: nextEntity(),
                            tsMs: strokeStartMs + UInt64(durMs),
                            startTsMs: strokeStartMs,
                            page: pid,
                            points: sPts,
                            widths: sWF,
                            pressures: sPR,
                            width: widthVal,
                            rgba: rgba,
                            tool: toolCode,
                            lineStyle: lStyle,
                            durationMs: durMs,
                            smooth: true
                        ))
                    } else {
                        widthFactors = stroke.points.map { lStyle == 0 ? BrushMath.clamp(0.45 + $0.pressure * 0.9, 0.25, 1.6) : 1.0 }
                        pressures = stroke.points.map { BrushMath.clamp($0.pressure, 0.15, 1.0) }
                        let strokeStartMs = UInt64((stroke.writtenAt ?? stroke.createdAt).timeIntervalSince1970 * 1000.0)
                        let durMs = UInt32(max(20, min(600_000, Int(((stroke.points.last?.time ?? 0.15) * 1000.0).rounded()))))
                        opBuffers.append(buildCreateInkOp(
                            entity: nextEntity(),
                            tsMs: strokeStartMs + UInt64(durMs),
                            startTsMs: strokeStartMs,
                            page: pid,
                            points: mappedPts,
                            widths: widthFactors,
                            pressures: pressures,
                            width: widthVal,
                            rgba: rgba,
                            tool: toolCode,
                            lineStyle: lStyle,
                            durationMs: durMs,
                            smooth: true
                        ))
                    }
                }

                // 3d) Text Boxes -> CreateBlock (kind = 0) + InsertString (pt=8) + ModifyStyle (pt=12)
                for txt in content.texts where isVisible(txt.layerID) {
                    let cleanText = txt.text
                    guard !cleanText.isEmpty || txt.paper?.hasVisibleDecoration == true else { continue }
                    let blockEnt = nextEntity()
                    let rot = CGFloat(txt.rotation ?? 0)
                    let mappedTL = mapPt(CGPoint(x: txt.x, y: txt.y))
                    let estH = max(txt.minimumHeight ?? 36.0, Double(max(1, cleanText.components(separatedBy: "\n").count)) * txt.fontSize * 1.45 + 14.0)
                    let mappedSize = CGSize(width: max(40, CGFloat(txt.width) * xf.scaleX), height: max(24, CGFloat(estH) * xf.scaleY))
                    let rotTL = rotatedTopLeft(unrotatedTopLeft: mappedTL, size: mappedSize, rotationRadians: rot)
                    opBuffers.append(buildCreateTextBlockOp(
                        entity: blockEnt,
                        tsMs: nowMs,
                        page: pid,
                        origin: rotTL,
                        size: mappedSize,
                        rotation: Float(rot),
                        paper: txt.paper
                    ))
                    if !cleanText.isEmpty {
                        let insEnt = nextEntity()
                        let blockRootAnchor = NTBSeqID(site: blockEnt.site, seq: blockEnt.seq, index: 0)
                        opBuffers.append(buildInsertStringOp(
                            entity: insEnt,
                            tsMs: nowMs,
                            anchor: blockRootAnchor,
                            owner: blockEnt,
                            text: cleanText
                        ))
                        let utf16Len = UInt32(max(1, cleanText.utf16.count))
                        let firstChar = NTBSeqID(site: insEnt.site, seq: insEnt.seq, index: 0)
                        let lastChar = NTBSeqID(site: insEnt.site, seq: insEnt.seq, index: utf16Len - 1)
                        opBuffers.append(buildModifyStyleOp(
                            entity: nextEntity(),
                            tsMs: nowMs,
                            start: firstChar,
                            end: lastChar,
                            bold: txt.bold,
                            italic: txt.italic == true,
                            underline: txt.underline == true,
                            strikethrough: false,
                            fontSize: Float(txt.fontSize * wScale),
                            rgba: NTBEncode.rgba(txt.colorHex, alphaOverride: 0xFF),
                            fontName: "Inter"
                        ))
                    }
                }
            }

            // 3e) Tapes -> Native Notability Tape (CreateInk tool = 3!)
            if includeTape {
                for tape in content.tapes where isVisible(tape.layerID) && tape.points.count >= 2 {
                    let mappedPts = tape.points.map { mapPt($0.cgPoint) }
                    let ones = [Double](repeating: 1.0, count: mappedPts.count)
                    let rgba = NTBEncode.rgba(tape.colorHex, alphaOverride: 0xFF)
                    opBuffers.append(buildCreateInkOp(
                        entity: nextEntity(),
                        tsMs: nowMs,
                        startTsMs: nowMs,
                        page: pid,
                        points: mappedPts,
                        widths: ones,
                        pressures: ones,
                        width: max(8.0, Float(tape.width * wScale)),
                        rgba: rgba,
                        tool: 3,
                        lineStyle: 1,
                        durationMs: 120,
                        smooth: true
                    ))
                }
            }
        }

        // 4) Audio Recordings -> CreateAsset + AudioRecording (pt=5)
        if !audioURLs.isEmpty {
            progress?(0.82, L10n("正在封装同步录音资源..."))
            for audioURL in audioURLs {
                guard let audioData = try? Data(contentsOf: audioURL), !audioData.isEmpty else { continue }
                let (hash, _) = registerAsset(data: audioData, ext: "mp4")
                let startSec = TimeInterval(audioURL.deletingPathExtension().lastPathComponent) ?? Date().timeIntervalSince1970
                let startMs = UInt64(max(0, startSec * 1000.0))
                let durSec = AVAssetDurationSeconds(url: audioURL)
                let endMs = startMs + UInt64(max(1000.0, durSec * 1000.0))
                opBuffers.append(buildAudioRecordingOp(
                    entity: nextEntity(),
                    tsMs: endMs,
                    hash: hash,
                    fileName: UUID().uuidString,
                    byteSize: UInt32(audioData.count),
                    startMs: startMs,
                    endMs: endMs
                ))
            }
        }

        // 5) Assemble final noteBundle FlatBuffer
        progress?(0.88, L10n("正在生成 noteBundle 二进制数据..."))
        let noteUUID = item.id
        let u = noteUUID.uuid
        let guidBytes: [UInt8] = [
            u.0, u.1, u.2, u.3, u.4, u.5, u.6, u.7,
            u.8, u.9, u.10, u.11, u.12, u.13, u.14, u.15
        ]
        let deviceIDStr = "_" + NTBEncode.hexString(Array(NTBEncode.sha512(Data(guidBytes)).prefix(16)))

        let rootFB = NTBFlatBufferBuilder(reserveRootOffset: true)
        let rootPos = rootFB.writeTable([
            (0, guidBytes),
            (3, [0, 0, 0, 0]),
            (4, NTBEncode.u64(nowMs)),
            (5, [0, 0, 0, 0]),
            (6, [0, 0, 0, 0]),
            (7, NTBEncode.u16(ntbBundleVersion))
        ])
        let devUpper = rootFB.writeString(deviceIDStr)
        let devLower = rootFB.writeString(deviceIDStr)
        rootFB.patchUOffset(tablePos: rootPos, slot: 3, target: devUpper)
        rootFB.patchUOffset(tablePos: rootPos, slot: 5, target: devLower)

        let opsVec = rootFB.writeUOffsetSlots(opBuffers.count)
        for (i, op) in opBuffers.enumerated() {
            rootFB.align(8)
            let base = rootFB.buf.count
            rootFB.buf.append(contentsOf: op.bytes)
            rootFB.patchUOffsetSlot(vecPos: opsVec, index: i, target: base + op.opPos)
        }
        rootFB.patchUOffset(tablePos: rootPos, slot: 6, target: opsVec)
        let noteBundleData = rootFB.finish(root: rootPos)

        // 6) Render real PNG thumbnail
        progress?(0.93, L10n("正在渲染缩略图并封装 .ntb..."))
        let thumbPNG = renderThumbnailPNG(item: item, ink: ink, store: store, pdfData: pdfData)

        // 7) Pack STORED UTF-8 ZIP in exact Notability member order
        let manifestJSON = "{\n  \"appVersion\" : \"16.16.2\"\n}"
        var zipEntries: [(String, Data)] = [
            ("version", Data("1".utf8)),
            ("noteBundle", noteBundleData)
        ]
        for asset in assetBlobs {
            zipEntries.append((asset.path, asset.data))
        }
        zipEntries.append(("manifest.json", Data(manifestJSON.utf8)))
        zipEntries.append(("index/ios/HandwritingIndex.fb", buildEmptyHandwritingIndex()))
        zipEntries.append(("thumbnail.png", thumbPNG))

        return buildStoredUTF8Zip(entries: zipEntries)
    }

    // MARK: - Op Builders (Self-Contained Forward-Offset Sub-Buffers)

    private static func writeOpWrapper(_ fb: NTBFlatBufferBuilder, entity: NTBEntityID, tsMs: UInt64, startTsMs: UInt64? = nil, pt: UInt8) -> Int {
        var fields: [(Int, [UInt8])] = [
            (0, NTBEncode.sf(entity)),
            (1, NTBEncode.u64(tsMs)),
            (4, [pt]),
            (5, [0, 0, 0, 0])
        ]
        if let start = startTsMs {
            fields.append((3, NTBEncode.u64(start)))
        }
        return fb.writeTable(fields)
    }

    private static func buildDocumentSetupOp(
        entity: NTBEntityID,
        tsMs: UInt64,
        title: String,
        locale: String,
        isWhiteboard: Bool,
        pageWidth: Float,
        pageHeight: Float,
        paperStyle: PaperStyle
    ) -> (Int, [UInt8]) {
        let fb = NTBFlatBufferBuilder(reserveRootOffset: false)
        let op = writeOpWrapper(fb, entity: entity, tsMs: tsMs, pt: ptDocumentSetup)
        let payload = fb.writeTable([
            (0, [0, 0, 0, 0]),
            (1, [0, 0, 0, 0]),
            (2, [0, 0, 0, 0]),
            (3, [1]),
            (4, [0, 0, 0, 0]),
            (5, NTBEncode.f32(13.0)),
            (6, [isWhiteboard ? 2 : 0]),
            (7, [0])
        ])
        let titleTbl = fb.writeTable([(0, [0, 0, 0, 0])])
        let titleStr = fb.writeString(title)
        fb.patchUOffset(tablePos: titleTbl, slot: 0, target: titleStr)

        let setBgTbl = fb.writeTable([(0, [0, 0, 0, 0])])
        let margins = NTBEncode.f32(0) + NTBEncode.f32(0) + NTBEncode.f32(36) + NTBEncode.f32(36)
        let pageBgTbl = fb.writeTable([
            (0, [0, 0, 0, 0]),
            (3, NTBEncode.xy(pageWidth, pageHeight)),
            (4, margins)
        ])
        let legacyIdx: UInt8 = (paperStyle.template == .none) ? 0 : 0x0D
        let spacing = Float(max(12.0, min(80.0, paperStyle.lineSpacing)))
        var psFields: [(Int, [UInt8])] = [
            (0, [0]),
            (1, NTBEncode.f32(spacing)),
            (2, [0]),
            (3, [0]),
            (5, [legacyIdx])
        ]
        if !paperStyle.isDefaultWhiteBackground {
            psFields.append((4, NTBEncode.rgba(paperStyle.backgroundHex, alphaOverride: 0xFF)))
        }
        let paperTbl = fb.writeTable(psFields)
        fb.patchUOffset(tablePos: pageBgTbl, slot: 0, target: paperTbl)
        fb.patchUOffset(tablePos: setBgTbl, slot: 0, target: pageBgTbl)

        let localeTbl = fb.writeTable([(0, [0, 0, 0, 0])])
        let localeStr = fb.writeString(locale)
        fb.patchUOffset(tablePos: localeTbl, slot: 0, target: localeStr)

        let fontStr = fb.writeString("Inter")

        fb.patchUOffset(tablePos: payload, slot: 0, target: titleTbl)
        fb.patchUOffset(tablePos: payload, slot: 1, target: setBgTbl)
        fb.patchUOffset(tablePos: payload, slot: 2, target: localeTbl)
        fb.patchUOffset(tablePos: payload, slot: 4, target: fontStr)
        fb.patchUOffset(tablePos: op, slot: 5, target: payload)
        return (op, fb.buf)
    }

    private static func buildCreateAssetOp(entity: NTBEntityID, tsMs: UInt64, hash: [UInt8]) -> (Int, [UInt8]) {
        let fb = NTBFlatBufferBuilder(reserveRootOffset: false)
        let op = writeOpWrapper(fb, entity: entity, tsMs: tsMs, pt: ptCreateAsset)
        let payload = fb.writeTable([(0, hash)])
        fb.patchUOffset(tablePos: op, slot: 5, target: payload)
        return (op, fb.buf)
    }

    private static func buildCreatePageOp(
        entity: NTBEntityID,
        tsMs: UInt64,
        prev: NTBSeqID?,
        width: Float,
        height: Float,
        pageCount: UInt32,
        isWhiteboard: Bool = false,
        pdfHash: [UInt8]?,
        pdfSize: UInt32,
        cropBoxes: [(Float, Float)]
    ) -> (Int, [UInt8]) {
        let fb = NTBFlatBufferBuilder(reserveRootOffset: false)
        let op = writeOpWrapper(fb, entity: entity, tsMs: tsMs, pt: ptCreatePage)
        var fields: [(Int, [UInt8])] = []
        if let prev { fields.append((0, NTBEncode.df(prev))) }
        if pageCount > 1 || (prev == nil && !isWhiteboard) {
            fields.append((2, NTBEncode.u32(pageCount)))
        }

        if let hash = pdfHash {
            fields.append((1, [0, 0, 0, 0]))
            let payload = fb.writeTable(fields)
            let bg = fb.writeTable([
                (1, [0, 0, 0, 0]),
                (3, NTBEncode.xy(width, height))
            ])
            var assetFields: [(Int, [UInt8])] = [(0, [0, 0, 0, 0])]
            let totalPages = UInt32(max(cropBoxes.count, Int(pageCount)))
            if totalPages > 1 { assetFields.append((2, NTBEncode.u32(totalPages))) }
            if pageCount > 1 { assetFields.append((3, NTBEncode.u32(pageCount))) }
            assetFields.append((5, [0, 0, 0, 0]))
            let pdfAsset = fb.writeTable(assetFields)

            let meta = fb.writeTable([
                (0, hash),
                (1, [0, 0, 0, 0]),
                (2, [0, 0, 0, 0]),
                (3, NTBEncode.u32(pdfSize))
            ])
            let fname = fb.writeString("\(NTBEncode.hexString(hash)).pdf")
            let mime = fb.writeString("application/pdf")
            fb.patchUOffset(tablePos: meta, slot: 1, target: fname)
            fb.patchUOffset(tablePos: meta, slot: 2, target: mime)

            var cropBytes = [UInt8]()
            cropBytes.reserveCapacity(Int(totalPages) * 8)
            for i in 0..<Int(totalPages) {
                let box = i < cropBoxes.count ? cropBoxes[i] : (width, height)
                cropBytes.append(contentsOf: NTBEncode.xy(box.0, box.1))
            }
            let cropVec = fb.writeStructVector(cropBytes, elementSize: 8)
            fb.patchUOffset(tablePos: pdfAsset, slot: 5, target: cropVec)
            fb.patchUOffset(tablePos: pdfAsset, slot: 0, target: meta)
            fb.patchUOffset(tablePos: bg, slot: 1, target: pdfAsset)
            fb.patchUOffset(tablePos: payload, slot: 1, target: bg)
            fb.patchUOffset(tablePos: op, slot: 5, target: payload)
        } else {
            let payload = fb.writeTable(fields)
            fb.patchUOffset(tablePos: op, slot: 5, target: payload)
        }
        return (op, fb.buf)
    }

    private static func buildCreateInkOp(
        entity: NTBEntityID,
        tsMs: UInt64,
        startTsMs: UInt64?,
        page: NTBSeqID,
        points: [CGPoint],
        widths: [Double],
        pressures: [Double],
        width: Float,
        rgba: [UInt8],
        tool: UInt8,
        lineStyle: UInt8,
        durationMs: UInt32?,
        smooth: Bool
    ) -> (Int, [UInt8]) {
        let fb = NTBFlatBufferBuilder(reserveRootOffset: false)
        let op = writeOpWrapper(fb, entity: entity, tsMs: tsMs, startTsMs: startTsMs, pt: ptCreateInk)
        let origin = points.first ?? .zero
        var fields: [(Int, [UInt8])] = [
            (0, NTBEncode.df(page)),
            (1, NTBEncode.xy(Float(origin.x), Float(origin.y))),
            (7, rgba),
            (8, NTBEncode.f32(max(0.2, width))),
            (9, [0, 0, 0, 0])
        ]
        if tool != 0 { fields.append((4, [tool])) }
        if lineStyle != 0 { fields.append((5, [lineStyle])) }
        if tool == 3 { fields.append((6, [0])) }
        if tool == 2 { fields.append((14, NTBEncode.u64(999_999))) }
        if let dur = durationMs { fields.append((15, NTBEncode.u32(dur))) }
        let payload = fb.writeTable(fields)
        let stream = buildInkPathStream(points: points, widths: widths, pressures: pressures, smooth: smooth)
        let blobPos = fb.writeByteVector(stream)
        fb.patchUOffset(tablePos: payload, slot: 9, target: blobPos)
        fb.patchUOffset(tablePos: op, slot: 5, target: payload)
        return (op, fb.buf)
    }

    /// Encodes a Notability `qT` path stream (f32 precision, attributed elements 0/2/3 with 6B attribute tails).
    private static func buildInkPathStream(points rawPoints: [CGPoint], widths rawWidths: [Double], pressures rawPressures: [Double], smooth: Bool) -> [UInt8] {
        var pts: [CGPoint] = []
        var wfs: [Double] = []
        var prs: [Double] = []
        pts.reserveCapacity(rawPoints.count)
        for i in 0..<rawPoints.count {
            let p = rawPoints[i]
            guard p.x.isFinite, p.y.isFinite else { continue }
            if let last = pts.last, hypot(p.x - last.x, p.y - last.y) < 0.08 { continue }
            pts.append(p)
            wfs.append(i < rawWidths.count ? rawWidths[i] : 1.0)
            prs.append(i < rawPressures.count ? rawPressures[i] : 0.8)
        }
        guard !pts.isEmpty else { return [] }
        if pts.count == 1 {
            pts.append(CGPoint(x: pts[0].x + 0.05, y: pts[0].y))
            wfs.append(wfs[0])
            prs.append(prs[0])
        }
        let origin = pts[0]

        func appendPt(_ s: inout [UInt8], _ p: CGPoint) {
            s.append(contentsOf: NTBEncode.f32(Float(p.x - origin.x)))
            s.append(contentsOf: NTBEncode.f32(Float(p.y - origin.y)))
        }

        func appendAttr(_ s: inout [UInt8], pr: Double, wf: Double) {
            s.append(contentsOf: NTBEncode.u16(NTBEncode.f32ToF16(Float(pr))))
            s.append(contentsOf: NTBEncode.u16(NTBEncode.f32ToF16(Float(wf))))
            s.append(0xFF)
            s.append(0x00)
        }

        var stream: [UInt8] = [1, 0, 0] // precision 1 (f32) + placeholder u16 count
        var elemCount: UInt16 = 0

        stream.append(3) // PATH_ATTR_MOVETO
        appendPt(&stream, origin)
        appendAttr(&stream, pr: prs[0], wf: wfs[0])
        elemCount += 1

        if !smooth || pts.count <= 2 {
            let limit = min(pts.count, Int(UInt16.max))
            for i in 1..<limit {
                stream.append(2) // PATH_ATTR_LINE
                appendPt(&stream, pts[i])
                appendAttr(&stream, pr: prs[i], wf: wfs[i])
                elemCount += 1
            }
        } else {
            // Smooth C¹ quadratic B-spline elevated to exact cubic Bézier elements (matches Notability native ink)
            var cur = pts[0]
            let maxCornerR: CGFloat = 6.0
            for i in 1..<(pts.count - 1) {
                if elemCount >= UInt16.max - 3 { break }
                let prev = pts[i - 1], curr = pts[i], next = pts[i + 1]
                let dIn = hypot(curr.x - prev.x, curr.y - prev.y)
                let dOut = hypot(next.x - curr.x, next.y - curr.y)
                if dIn < 1e-4 || dOut < 1e-4 { continue }
                let rIn = min(dIn * 0.5, maxCornerR)
                let rOut = min(dOut * 0.5, maxCornerR)
                let a = (i == 1 && dIn <= maxCornerR * 2) ? prev : CGPoint(
                    x: curr.x + (prev.x - curr.x) * (rIn / dIn),
                    y: curr.y + (prev.y - curr.y) * (rIn / dIn)
                )
                let b = (i == pts.count - 2 && dOut <= maxCornerR * 2) ? next : CGPoint(
                    x: curr.x + (next.x - curr.x) * (rOut / dOut),
                    y: curr.y + (next.y - curr.y) * (rOut / dOut)
                )
                if hypot(a.x - cur.x, a.y - cur.y) > 0.05 {
                    stream.append(2)
                    appendPt(&stream, a)
                    appendAttr(&stream, pr: prs[i], wf: wfs[i])
                    elemCount += 1
                }
                let c1 = CGPoint(x: a.x + (curr.x - a.x) * (2.0 / 3.0), y: a.y + (curr.y - a.y) * (2.0 / 3.0))
                let c2 = CGPoint(x: b.x + (curr.x - b.x) * (2.0 / 3.0), y: b.y + (curr.y - b.y) * (2.0 / 3.0))
                stream.append(0) // PATH_ATTR_CUBIC
                appendPt(&stream, c1)
                appendPt(&stream, c2)
                appendPt(&stream, b)
                appendAttr(&stream, pr: prs[i], wf: wfs[i])
                elemCount += 1
                cur = b
            }
            let last = pts[pts.count - 1]
            if hypot(last.x - cur.x, last.y - cur.y) > 0.05 && elemCount < UInt16.max {
                stream.append(2)
                appendPt(&stream, last)
                appendAttr(&stream, pr: prs.last ?? 1.0, wf: wfs.last ?? 1.0)
                elemCount += 1
            }
        }

        stream[1] = UInt8(elemCount & 0xFF)
        stream[2] = UInt8((elemCount >> 8) & 0xFF)
        return stream
    }

    private static func buildCreateShapeLineOp(
        entity: NTBEntityID,
        tsMs: UInt64,
        page: NTBSeqID,
        start: CGPoint,
        end: CGPoint,
        c1: CGPoint?,
        c2: CGPoint?,
        rgba: [UInt8],
        borderWidth: Float,
        lineStyle: UInt8
    ) -> (Int, [UInt8]) {
        let fb = NTBFlatBufferBuilder(reserveRootOffset: false)
        let op = writeOpWrapper(fb, entity: entity, tsMs: tsMs, pt: ptCreateShape)
        var fields: [(Int, [UInt8])] = [
            (0, NTBEncode.df(page)),
            (1, NTBEncode.xy(Float(start.x), Float(start.y))),
            (4, [1]), // DEF_LINE
            (5, [0, 0, 0, 0]),
            (9, rgba),
            (10, NTBEncode.f32(borderWidth))
        ]
        if lineStyle > 1 { fields.append((7, [lineStyle])) }
        let payload = fb.writeTable(fields)
        var defFields: [(Int, [UInt8])] = [
            (0, NTBEncode.xy(0, 0)),
            (3, NTBEncode.xy(Float(end.x - start.x), Float(end.y - start.y)))
        ]
        if let c1 {
            defFields.append((1, NTBEncode.xy(Float(c1.x - start.x), Float(c1.y - start.y))))
        }
        if let c2 {
            defFields.append((2, NTBEncode.xy(Float(c2.x - start.x), Float(c2.y - start.y))))
        }
        let defTbl = fb.writeTable(defFields)
        fb.patchUOffset(tablePos: payload, slot: 5, target: defTbl)
        fb.patchUOffset(tablePos: op, slot: 5, target: payload)
        return (op, fb.buf)
    }

    private static func buildCreateShapePolygonOp(
        entity: NTBEntityID,
        tsMs: UInt64,
        page: NTBSeqID,
        points: [CGPoint],
        rotation: Float,
        strokeRGBA: [UInt8],
        fillRGBA: [UInt8]?,
        borderWidth: Float,
        lineStyle: UInt8
    ) -> (Int, [UInt8]) {
        let fb = NTBFlatBufferBuilder(reserveRootOffset: false)
        let op = writeOpWrapper(fb, entity: entity, tsMs: tsMs, pt: ptCreateShape)
        let box = boundingBox(of: points)
        var fields: [(Int, [UInt8])] = [
            (0, NTBEncode.df(page)),
            (1, NTBEncode.xy(Float(box.minX), Float(box.minY))),
            (4, [2]), // DEF_POLYGON
            (5, [0, 0, 0, 0]),
            (9, strokeRGBA),
            (10, NTBEncode.f32(borderWidth))
        ]
        if abs(rotation) > 1e-4 { fields.append((2, NTBEncode.f32(rotation))) }
        if lineStyle > 1 { fields.append((7, [lineStyle])) }
        if let fill = fillRGBA { fields.append((11, fill)) }
        let payload = fb.writeTable(fields)
        let defTbl = fb.writeTable([(0, [0, 0, 0, 0])])
        var rel = [UInt8]()
        rel.reserveCapacity(points.count * 8)
        for p in points {
            rel.append(contentsOf: NTBEncode.xy(Float(p.x - box.minX), Float(p.y - box.minY)))
        }
        let vecPos = fb.writeStructVector(rel, elementSize: 8)
        fb.patchUOffset(tablePos: defTbl, slot: 0, target: vecPos)
        fb.patchUOffset(tablePos: payload, slot: 5, target: defTbl)
        fb.patchUOffset(tablePos: op, slot: 5, target: payload)
        return (op, fb.buf)
    }

    private static func buildCreateShapeEllipseOp(
        entity: NTBEntityID,
        tsMs: UInt64,
        page: NTBSeqID,
        rect: CGRect,
        rotation: Float,
        strokeRGBA: [UInt8],
        fillRGBA: [UInt8]?,
        borderWidth: Float,
        lineStyle: UInt8
    ) -> (Int, [UInt8]) {
        let fb = NTBFlatBufferBuilder(reserveRootOffset: false)
        let op = writeOpWrapper(fb, entity: entity, tsMs: tsMs, pt: ptCreateShape)
        var fields: [(Int, [UInt8])] = [
            (0, NTBEncode.df(page)),
            (1, NTBEncode.xy(Float(rect.minX), Float(rect.minY))),
            (4, [3]), // DEF_NORMAL (Ellipse)
            (5, [0, 0, 0, 0]),
            (9, strokeRGBA),
            (10, NTBEncode.f32(borderWidth))
        ]
        if abs(rotation) > 1e-4 { fields.append((2, NTBEncode.f32(rotation))) }
        if lineStyle > 1 { fields.append((7, [lineStyle])) }
        if let fill = fillRGBA { fields.append((11, fill)) }
        let payload = fb.writeTable(fields)
        let defTbl = fb.writeTable([(1, NTBEncode.xy(Float(rect.width), Float(rect.height)))])
        fb.patchUOffset(tablePos: payload, slot: 5, target: defTbl)
        fb.patchUOffset(tablePos: op, slot: 5, target: payload)
        return (op, fb.buf)
    }

    private static func buildCreateConnectorOp(
        entity: NTBEntityID,
        tsMs: UInt64,
        page: NTBSeqID,
        start: CGPoint,
        end: CGPoint,
        rgba: [UInt8],
        width: Float,
        lineStyle: UInt8,
        endArrow: Bool
    ) -> (Int, [UInt8]) {
        let fb = NTBFlatBufferBuilder(reserveRootOffset: false)
        let op = writeOpWrapper(fb, entity: entity, tsMs: tsMs, pt: ptCreateConnector)
        var fields: [(Int, [UInt8])] = [
            (0, [2]),
            (1, [0, 0, 0, 0]),
            (2, [2]),
            (3, [0, 0, 0, 0]),
            (4, [lineStyle]),
            (10, rgba),
            (11, NTBEncode.f32(width))
        ]
        if endArrow { fields.append((7, [2])) }
        let payload = fb.writeTable(fields)

        fb.align(4)
        let startStructPos = fb.buf.count
        fb.buf.append(contentsOf: NTBEncode.connectorEndpoint(page: page, point: start))
        fb.align(4)
        let endStructPos = fb.buf.count
        fb.buf.append(contentsOf: NTBEncode.connectorEndpoint(page: page, point: end))

        fb.patchUOffset(tablePos: payload, slot: 1, target: startStructPos)
        fb.patchUOffset(tablePos: payload, slot: 3, target: endStructPos)
        fb.patchUOffset(tablePos: op, slot: 5, target: payload)
        return (op, fb.buf)
    }

    private static func buildCreateImageBlockOp(
        entity: NTBEntityID,
        tsMs: UInt64,
        page: NTBSeqID,
        origin: CGPoint,
        size: CGSize,
        rotation: Float,
        hash: [UInt8],
        fileName: String,
        mime: String,
        byteSize: UInt32,
        intrinsicDims: (Float, Float),
        crop: [Float]?
    ) -> (Int, [UInt8]) {
        let fb = NTBFlatBufferBuilder(reserveRootOffset: false)
        let op = writeOpWrapper(fb, entity: entity, tsMs: tsMs, pt: ptCreateBlock)
        var fields: [(Int, [UInt8])] = [
            (0, [1]), // kind = Image
            (1, [1]),
            (2, NTBEncode.df(page)),
            (3, NTBEncode.xy(Float(origin.x), Float(origin.y))),
            (6, NTBEncode.xy(Float(size.width), Float(size.height))),
            (10, [0, 0, 0, 0])
        ]
        if abs(rotation) > 1e-4 { fields.append((4, NTBEncode.f32(rotation))) }
        if let crop, crop.count == 4 {
            fields.append((11, NTBEncode.f32(crop[0]) + NTBEncode.f32(crop[1]) + NTBEncode.f32(crop[2]) + NTBEncode.f32(crop[3])))
        }
        let payload = fb.writeTable(fields)
        let imgAsset = fb.writeTable([
            (0, [0, 0, 0, 0]),
            (1, NTBEncode.xy(intrinsicDims.0, intrinsicDims.1))
        ])
        let meta = fb.writeTable([
            (0, hash),
            (1, [0, 0, 0, 0]),
            (2, [0, 0, 0, 0]),
            (3, NTBEncode.u32(byteSize))
        ])
        let fnPos = fb.writeString(fileName)
        let mimePos = fb.writeString(mime)
        fb.patchUOffset(tablePos: meta, slot: 1, target: fnPos)
        fb.patchUOffset(tablePos: meta, slot: 2, target: mimePos)
        fb.patchUOffset(tablePos: imgAsset, slot: 0, target: meta)
        fb.patchUOffset(tablePos: payload, slot: 10, target: imgAsset)
        fb.patchUOffset(tablePos: op, slot: 5, target: payload)
        return (op, fb.buf)
    }

    private static func buildCreateTextBlockOp(
        entity: NTBEntityID,
        tsMs: UInt64,
        page: NTBSeqID,
        origin: CGPoint,
        size: CGSize,
        rotation: Float,
        paper: BoxPaper?
    ) -> (Int, [UInt8]) {
        let fb = NTBFlatBufferBuilder(reserveRootOffset: false)
        let op = writeOpWrapper(fb, entity: entity, tsMs: tsMs, pt: ptCreateBlock)
        var fields: [(Int, [UInt8])] = [
            (1, [1]),
            (2, NTBEncode.df(page)),
            (3, NTBEncode.xy(Float(origin.x), Float(origin.y))),
            (6, NTBEncode.xy(Float(size.width), Float(size.height))),
            (15, [0, 0, 0, 0])
        ]
        if abs(rotation) > 1e-4 { fields.append((4, NTBEncode.f32(rotation))) }
        let payload = fb.writeTable(fields)
        var paperFields: [(Int, [UInt8])] = [
            (0, [0]),
            (1, NTBEncode.f32(Float(paper?.spacing ?? 36.0))),
            (2, [0]),
            (3, [0]),
            (5, [0])
        ]
        if let hex = paper?.color, !hex.isEmpty {
            paperFields.append((4, NTBEncode.rgba(hex, alphaOverride: 0xFF)))
        }
        let paperTbl = fb.writeTable(paperFields)
        fb.patchUOffset(tablePos: payload, slot: 15, target: paperTbl)
        fb.patchUOffset(tablePos: op, slot: 5, target: payload)
        return (op, fb.buf)
    }

    private static func buildInsertStringOp(
        entity: NTBEntityID,
        tsMs: UInt64,
        anchor: NTBSeqID?,
        owner: NTBEntityID?,
        text: String
    ) -> (Int, [UInt8]) {
        let fb = NTBFlatBufferBuilder(reserveRootOffset: false)
        let op = writeOpWrapper(fb, entity: entity, tsMs: tsMs, pt: ptInsertString)
        var fields: [(Int, [UInt8])] = [(1, [0, 0, 0, 0])]
        if let anchor { fields.append((0, NTBEncode.df(anchor))) }
        if let owner { fields.append((2, NTBEncode.sf(owner))) }
        let payload = fb.writeTable(fields)
        let strPos = fb.writeString(text)
        fb.patchUOffset(tablePos: payload, slot: 1, target: strPos)
        fb.patchUOffset(tablePos: op, slot: 5, target: payload)
        return (op, fb.buf)
    }

    private static func buildModifyStyleOp(
        entity: NTBEntityID,
        tsMs: UInt64,
        start: NTBSeqID,
        end: NTBSeqID,
        bold: Bool,
        italic: Bool,
        underline: Bool,
        strikethrough: Bool,
        fontSize: Float,
        rgba: [UInt8],
        fontName: String
    ) -> (Int, [UInt8]) {
        let fb = NTBFlatBufferBuilder(reserveRootOffset: false)
        let op = writeOpWrapper(fb, entity: entity, tsMs: tsMs, pt: ptModifyStyle)
        let payload = fb.writeTable([
            (0, NTBEncode.boundary(start, after: false)),
            (1, NTBEncode.boundary(end, after: true)),
            (3, [0, 0, 0, 0]),
            (4, [0, 0, 0, 0]),
            (5, [0, 0, 0, 0]),
            (7, [0, 0, 0, 0]),
            (8, [0, 0, 0, 0]),
            (9, [0, 0, 0, 0]),
            (11, [0, 0, 0, 0])
        ])
        let boldT = fb.writeTable([(0, [bold ? 1 : 0])])
        let italT = fb.writeTable([(0, [italic ? 1 : 0])])
        let ulineT = fb.writeTable([(0, [underline ? 1 : 0])])
        let fontT = fb.writeTable([(0, [0, 0, 0, 0])])
        let fname = fb.writeString(fontName)
        let sizeT = fb.writeTable([(0, NTBEncode.f32(max(6, min(144, fontSize))))])
        let colT = fb.writeTable([(0, rgba)])
        let strikeT = fb.writeTable([(0, [strikethrough ? 1 : 0])])

        fb.patchUOffset(tablePos: fontT, slot: 0, target: fname)
        fb.patchUOffset(tablePos: payload, slot: 3, target: boldT)
        fb.patchUOffset(tablePos: payload, slot: 4, target: italT)
        fb.patchUOffset(tablePos: payload, slot: 5, target: ulineT)
        fb.patchUOffset(tablePos: payload, slot: 7, target: fontT)
        fb.patchUOffset(tablePos: payload, slot: 8, target: sizeT)
        fb.patchUOffset(tablePos: payload, slot: 9, target: colT)
        fb.patchUOffset(tablePos: payload, slot: 11, target: strikeT)
        fb.patchUOffset(tablePos: op, slot: 5, target: payload)
        return (op, fb.buf)
    }

    private static func buildAudioRecordingOp(
        entity: NTBEntityID,
        tsMs: UInt64,
        hash: [UInt8],
        fileName: String,
        byteSize: UInt32,
        startMs: UInt64,
        endMs: UInt64
    ) -> (Int, [UInt8]) {
        let fb = NTBFlatBufferBuilder(reserveRootOffset: false)
        let op = writeOpWrapper(fb, entity: entity, tsMs: tsMs, pt: ptAudioRecording)
        let payload = fb.writeTable([
            (0, [0, 0, 0, 0]),
            (1, NTBEncode.u64(startMs)),
            (2, NTBEncode.u64(endMs))
        ])
        let info = fb.writeTable([(0, [0, 0, 0, 0])])
        let meta = fb.writeTable([
            (0, hash),
            (1, [0, 0, 0, 0]),
            (2, [0, 0, 0, 0]),
            (3, NTBEncode.u32(byteSize))
        ])
        let fnPos = fb.writeString(fileName)
        let mimePos = fb.writeString("audio/mp4")
        fb.patchUOffset(tablePos: meta, slot: 1, target: fnPos)
        fb.patchUOffset(tablePos: meta, slot: 2, target: mimePos)
        fb.patchUOffset(tablePos: info, slot: 0, target: meta)
        fb.patchUOffset(tablePos: payload, slot: 0, target: info)
        fb.patchUOffset(tablePos: op, slot: 5, target: payload)
        return (op, fb.buf)
    }

    // MARK: - Export Utility Helpers

    private static func boundingBox(of pts: [CGPoint]) -> CGRect {
        var minX = CGFloat.greatestFiniteMagnitude
        var minY = CGFloat.greatestFiniteMagnitude
        var maxX = -CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude
        for p in pts {
            if p.x < minX { minX = p.x }
            if p.y < minY { minY = p.y }
            if p.x > maxX { maxX = p.x }
            if p.y > maxY { maxY = p.y }
        }
        guard minX <= maxX, minY <= maxY else { return .zero }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private static func downsamplePolygon(_ pts: [CGPoint], maxCount: Int) -> [CGPoint] {
        guard pts.count > maxCount, maxCount >= 3 else { return pts }
        var out: [CGPoint] = []
        out.reserveCapacity(maxCount)
        let step = Double(pts.count - 1) / Double(maxCount - 1)
        for i in 0..<maxCount {
            let idx = min(pts.count - 1, Int((Double(i) * step).rounded()))
            out.append(pts[idx])
        }
        return out
    }

    private static func pdfHasNonBlankContent(_ doc: PDFDocument) -> Bool {
        let sampleCount = min(doc.pageCount, 3)
        for i in 0..<sampleCount {
            guard let page = doc.page(at: i) else { continue }
            if let s = page.string, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            if !page.annotations.isEmpty { return true }
            if let cgPage = page.pageRef, let dict = cgPage.dictionary {
                var stream: CGPDFStreamRef?
                if CGPDFDictionaryGetStream(dict, "Contents", &stream), let stream {
                    var fmt: CGPDFDataFormat = .raw
                    if let cfData = CGPDFStreamCopyData(stream, &fmt) as Data?, cfData.count > 48 {
                        return true
                    }
                }
                var arr: CGPDFArrayRef?
                if CGPDFDictionaryGetArray(dict, "Contents", &arr), let arr, CGPDFArrayGetCount(arr) > 0 {
                    return true
                }
            }
        }
        return false
    }

    private static func repairDegeneratePDFBoxes(_ data: Data) -> Data {
        // Guard against `/MediaBox [0 0 0 0]` stubs that crash PDFTron in Notability
        guard let str = String(data: data, encoding: .isoLatin1),
              str.contains("[0 0 0 0]") else { return data }
        var bytes = [UInt8](data)
        let patterns: [([UInt8], [UInt8])] = [
            (Array("/MediaBox".utf8), Array("/InkPgMBx".utf8)),
            (Array("/CropBox".utf8), Array("/InkPgCB".utf8))
        ]
        for (needle, repl) in patterns {
            var i = 0
            while i + needle.count + 12 < bytes.count {
                if bytes[i..<(i + needle.count)].elementsEqual(needle) {
                    var j = i + needle.count
                    while j < bytes.count && (bytes[j] == 0x20 || bytes[j] == 0x0A || bytes[j] == 0x0D) { j += 1 }
                    if j + 9 <= bytes.count, String(bytes: bytes[j..<(j + 9)], encoding: .ascii) == "[0 0 0 0]" {
                        for k in 0..<repl.count { bytes[i + k] = repl[k] }
                    }
                }
                i += 1
            }
        }
        return Data(bytes)
    }

    private static func sniffImageAsset(_ data: Data) -> (ext: String, mime: String) {
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return ("png", "image/png") }
        if data.starts(with: [0x47, 0x49, 0x46, 0x38]) { return ("gif", "image/gif") }
        if data.count >= 12 && data.starts(with: [0x52, 0x49, 0x46, 0x46]) && data[8..<12].elementsEqual([0x57, 0x45, 0x50, 0x50]) {
            return ("webp", "image/webp")
        }
        return ("jpeg", "image/jpeg")
    }

    private static func sniffImageDims(_ data: Data) -> (Float, Float)? {
        guard let img = UIImage(data: data) else { return nil }
        let w = Float(img.size.width * img.scale)
        let h = Float(img.size.height * img.scale)
        return (w > 1 && h > 1) ? (w, h) : nil
    }

    private static func AVAssetDurationSeconds(url: URL) -> Double {
        let asset = AVURLAsset(url: url)
        let sec = CMTimeGetSeconds(asset.duration)
        return (sec.isFinite && sec > 0) ? sec : 1.0
    }

    private static func renderThumbnailPNG(item: LibraryItem, ink: DocumentInkData, store: DocumentStore?, pdfData: Data?) -> Data {
        let size = CGSize(width: 420, height: item.isWhiteboard ? 420 : 544)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        let img = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            let cg = ctx.cgContext
            let bgHex = ink.documentPaperStyle.backgroundHex
            UIColor(hex: bgHex).setFill()
            cg.fill(CGRect(origin: .zero, size: size))
            if item.isWhiteboard {
                let wbRect = DocumentStore.whiteboardWorldRect(ink: ink, padding: 48)
                let scale = min(size.width / max(1, wbRect.width), size.height / max(1, wbRect.height))
                cg.saveGState()
                cg.translateBy(x: (size.width - wbRect.width * scale) * 0.5, y: (size.height - wbRect.height * scale) * 0.5)
                cg.scaleBy(x: scale, y: scale)
                cg.translateBy(x: -wbRect.minX, y: -wbRect.minY)
                StrokeRenderer.drawPage(
                    template: ink.documentPaperStyle.template,
                    content: ink.content(for: 0),
                    layers: ink.layers,
                    in: wbRect,
                    context: cg,
                    paperStyle: ink.documentPaperStyle
                )
                cg.restoreGState()
            } else {
                let pdfDoc = pdfData.flatMap { PDFDocument(data: $0) }
                let pageBounds = pdfDoc?.page(at: 0)?.bounds(for: .cropBox) ?? CGRect(origin: .zero, size: ink.documentPaperStyle.pageDimensions)
                let scale = min(size.width / max(1, pageBounds.width), size.height / max(1, pageBounds.height))
                cg.saveGState()
                cg.scaleBy(x: scale, y: scale)
                if let page = pdfDoc?.page(at: 0) {
                    cg.saveGState()
                    cg.translateBy(x: 0, y: pageBounds.height)
                    cg.scaleBy(x: 1, y: -1)
                    cg.translateBy(x: -pageBounds.origin.x, y: -pageBounds.origin.y)
                    page.draw(with: .cropBox, to: cg)
                    cg.restoreGState()
                }
                StrokeRenderer.drawPage(
                    template: ink.effectivePaperStyle(for: 0).template,
                    content: ink.content(for: 0),
                    layers: ink.layers,
                    in: CGRect(origin: .zero, size: pageBounds.size),
                    context: cg,
                    paperStyle: ink.effectivePaperStyle(for: 0)
                )
                cg.restoreGState()
            }
        }
        return img.pngData() ?? minimalPNG()
    }

    private static func minimalPNG() -> Data {
        Data([
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
            0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
            0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x44, 0x41, 0x54,
            0x78, 0xDA, 0x63, 0x00, 0x01, 0x00, 0x00, 0x05, 0x00, 0x01,
            0x0D, 0x0A, 0x2D, 0xB4,
            0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82
        ])
    }

    /// Minimal valid empty `index/ios/HandwritingIndex.fb` FlatBuffer matching native Notability exports.
    private static func buildEmptyHandwritingIndex() -> Data {
        Data([
            0x10, 0x00, 0x00, 0x00,
            0x0C, 0x00, 0x14, 0x00, 0x13, 0x00, 0x12, 0x00, 0x0C, 0x00, 0x04, 0x00,
            0x0C, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x10, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x05, 0x04,
            0x08, 0x00, 0x0C, 0x00, 0x08, 0x00, 0x04, 0x00,
            0x08, 0x00, 0x00, 0x00,
            0x08, 0x00, 0x00, 0x00,
            0x04, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00
        ])
    }

    /// Writes a native-compatible STORED (uncompressed, method 0) UTF-8 PKZIP container matching Notability `.ntb`.
    private static func buildStoredUTF8Zip(entries: [(String, Data)]) -> Data {
        var out = Data()
        var central = Data()
        var count: UInt16 = 0

        func appendU16(_ d: inout Data, _ v: UInt16) {
            d.append(UInt8(v & 0xFF))
            d.append(UInt8((v >> 8) & 0xFF))
        }
        func appendU32(_ d: inout Data, _ v: UInt32) {
            d.append(UInt8(v & 0xFF))
            d.append(UInt8((v >> 8) & 0xFF))
            d.append(UInt8((v >> 16) & 0xFF))
            d.append(UInt8((v >> 24) & 0xFF))
        }

        for (name, data) in entries {
            guard count < UInt16.max else { break }
            let nameBytes = Data(name.utf8)
            let crc = crc32IEEE(data)
            let len = UInt32(data.count)
            let localOffset = UInt32(out.count)

            // Local file header (0x04034b50)
            appendU32(&out, 0x0403_4B50)
            appendU16(&out, 20)     // version needed
            appendU16(&out, 0x0800) // UTF-8 filename flag
            appendU16(&out, 0)      // method: STORED (0)
            appendU16(&out, 0)      // mod time
            appendU16(&out, 0x0021) // mod date
            appendU32(&out, crc)
            appendU32(&out, len)
            appendU32(&out, len)
            appendU16(&out, UInt16(nameBytes.count))
            appendU16(&out, 0)
            out.append(nameBytes)
            out.append(data)

            // Central directory header (0x02014b50)
            appendU32(&central, 0x0201_4B50)
            appendU16(&central, 20)
            appendU16(&central, 20)
            appendU16(&central, 0x0800)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU16(&central, 0x0021)
            appendU32(&central, crc)
            appendU32(&central, len)
            appendU32(&central, len)
            appendU16(&central, UInt16(nameBytes.count))
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU32(&central, 0)
            appendU32(&central, localOffset)
            central.append(nameBytes)

            count += 1
        }

        let cdOffset = UInt32(out.count)
        let cdSize = UInt32(central.count)
        out.append(central)

        // End of central directory (0x06054b50)
        appendU32(&out, 0x0605_4B50)
        appendU16(&out, 0)
        appendU16(&out, 0)
        appendU16(&out, count)
        appendU16(&out, count)
        appendU32(&out, cdSize)
        appendU32(&out, cdOffset)
        appendU16(&out, 0)
        return out
    }

    private static func crc32IEEE(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (0xEDB8_8320 ^ (crc >> 1)) : (crc >> 1)
            }
        }
        return ~crc
    }
}

// MARK: - DocumentStore `.ntb` Import Extension

extension DocumentStore {
    /// Imports a Notability `.ntb` package into the library as a fully editable note or infinite whiteboard
    /// (preserving vector ink, shapes, connectors, tape, text boxes, images, PDF background, and synced audio).
    @discardableResult
    func importNTBArchive(from url: URL, targetFolder: String? = nil) -> LibraryItem? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            errorMessage = L10n("无法读取该 .ntb 文件。")
            return nil
        }
        return importNTBArchiveData(
            data,
            fallbackTitle: url.deletingPathExtension().lastPathComponent,
            targetFolder: targetFolder
        )
    }

    @discardableResult
    func importNTBArchiveData(_ data: Data, fallbackTitle: String, targetFolder: String? = nil) -> LibraryItem? {
        do {
            let parsed = try NTBArchiveService.parseNTB(data: data, fallbackTitle: fallbackTitle)
            let resolvedFolder = (targetFolder ?? "未分类").trimmingCharacters(in: .whitespacesAndNewlines)
            let folder = resolvedFolder.isEmpty ? "未分类" : resolvedFolder

            let item = LibraryItem(
                id: UUID(),
                title: parsed.title.isEmpty ? fallbackTitle : parsed.title,
                modifiedAt: Date(),
                pageCount: parsed.pageCount,
                isNotebook: parsed.isNotebook,
                isWhiteboard: parsed.isWhiteboard,
                folder: folder
            )

            let fm = FileManager.default
            let dir = folderURL(for: item)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)

            if !item.isWhiteboard {
                if let pdfData = parsed.pdfData, let pdf = PDFDocument(data: pdfData), pdf.pageCount > 0 {
                    try pdfData.write(to: pdfURL(for: item), options: .atomic)
                } else {
                    let blank = Self.blankPDFData(pageSize: parsed.paperStyle.pageDimensions, pages: max(1, parsed.pageCount))
                    try blank.write(to: pdfURL(for: item), options: .atomic)
                }
            }

            // Persist high-res original images to `Media/` and attach filenames on ImageAnnotations
            var ink = parsed.ink
            if !parsed.highResImages.isEmpty {
                var savedNames: [UUID: String] = [:]
                for (imgID, uiImg) in parsed.highResImages {
                    if let name = saveHighResImage(uiImg, for: item, id: imgID) {
                        savedNames[imgID] = name
                    }
                }
                for (pageKey, imgs) in ink.imagePages {
                    ink.imagePages[pageKey] = imgs.map { ann in
                        var copy = ann
                        if let name = savedNames[ann.id] { copy.sourceImageFilename = name }
                        return copy
                    }
                }
            }

            try saveInk(ink, for: item)

            // Restore embedded audio recordings (`Audio/<timestamp>.m4a`)
            if !parsed.audioFiles.isEmpty {
                let audioDir = audioFolderURL(for: item)
                try fm.createDirectory(at: audioDir, withIntermediateDirectories: true)
                for file in parsed.audioFiles {
                    let base = (file.name as NSString).lastPathComponent
                    guard !base.isEmpty else { continue }
                    try? file.data.write(to: audioDir.appendingPathComponent(base), options: .atomic)
                }
            }

            addFolder(folder)
            registerImportedItem(item)
            return item
        } catch {
            errorMessage = L10nFormat("导入 .ntb 文件失败：%@", error.localizedDescription)
            return nil
        }
    }
}
