import AVFoundation
import Compression
import Foundation
import LAME

/// Transcodes recorded `.m4a` audio notes into standard 128 kbps `.mp3` files
/// using LAME, and packs exported PDF/PNG + audio files into a UTF-8 `.zip` archive.
enum AudioArchiveExporter {

    enum ExportError: LocalizedError {
        case readerSetupFailed
        case lameInitFailed
        case zipWriteFailed

        var errorDescription: String? {
            switch self {
            case .readerSetupFailed: return "无法读取录音音频轨道。"
            case .lameInitFailed: return "MP3 编码器初始化失败。"
            case .zipWriteFailed: return "创建导出压缩包失败。"
            }
        }
    }

    // MARK: - M4A -> MP3 Transcoding (44.1 kHz, 128 kbps CBR Mono MP3)

    static func transcodeToMP3(sourceURL: URL, destinationURL: URL) throws {
        let asset = AVURLAsset(url: sourceURL)
        guard let track = asset.tracks(withMediaType: .audio).first else {
            throw ExportError.readerSetupFailed
        }

        let sampleRate: Int32 = 44100
        let reader = try AVAssetReader(asset: asset)
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Double(sampleRate),
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let trackOutput = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        trackOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(trackOutput) else {
            throw ExportError.readerSetupFailed
        }
        reader.add(trackOutput)
        guard reader.startReading() else {
            throw ExportError.readerSetupFailed
        }

        guard let gfp = lame_init() else {
            throw ExportError.lameInitFailed
        }
        defer { lame_close(gfp) }

        lame_set_in_samplerate(gfp, sampleRate)
        lame_set_num_channels(gfp, 2)
        lame_set_mode(gfp, MONO)
        lame_set_brate(gfp, 128)
        lame_set_quality(gfp, 2)
        guard lame_init_params(gfp) >= 0 else {
            throw ExportError.lameInitFailed
        }

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }
        FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: destinationURL)
        defer { try? outHandle.close() }

        var mp3Buffer = [UInt8](repeating: 0, count: 163840)

        while reader.status == .reading {
            guard let sampleBuffer = trackOutput.copyNextSampleBuffer() else { break }
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            let totalBytes = CMBlockBufferGetDataLength(blockBuffer)
            // 2 channels * 2 bytes (Int16) = 4 bytes per audio frame.
            let frameCount = totalBytes / 4
            guard frameCount > 0 else { continue }

            var pcmShorts = [Int16](repeating: 0, count: frameCount * 2)
            let copyStatus = pcmShorts.withUnsafeMutableBytes { rawBuf -> OSStatus in
                guard let base = rawBuf.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0,
                                                  dataLength: frameCount * 4,
                                                  destination: base)
            }
            guard copyStatus == kCMBlockBufferNoErr else { continue }

            let requiredMP3Size = Int(Double(frameCount) * 1.25) + 7200
            if mp3Buffer.count < requiredMP3Size {
                mp3Buffer = [UInt8](repeating: 0, count: requiredMP3Size)
            }

            let encodedBytes: Int32 = pcmShorts.withUnsafeMutableBufferPointer { pcmPtr in
                mp3Buffer.withUnsafeMutableBufferPointer { mp3Ptr in
                    lame_encode_buffer_interleaved(
                        gfp,
                        pcmPtr.baseAddress,
                        Int32(frameCount),
                        mp3Ptr.baseAddress,
                        Int32(mp3Ptr.count)
                    )
                }
            }
            if encodedBytes > 0 {
                outHandle.write(Data(mp3Buffer.prefix(Int(encodedBytes))))
            }
        }

        let flushedBytes: Int32 = mp3Buffer.withUnsafeMutableBufferPointer { mp3Ptr in
            lame_encode_flush(gfp, mp3Ptr.baseAddress, Int32(mp3Ptr.count))
        }
        if flushedBytes > 0 {
            outHandle.write(Data(mp3Buffer.prefix(Int(flushedBytes))))
        }
    }

    // MARK: - Pure-Swift UTF-8 PKZIP Archive Writer

    struct ZipEntry {
        var fileName: String
        var data: Data
        var modifiedDate: Date = Date()
    }

    static func writeZip(entries: [ZipEntry], to destinationURL: URL) throws {
        var archive = Data()
        var centralDirectory = Data()
        var entryCount: UInt16 = 0

        for entry in entries {
            guard entryCount < UInt16.max else { break }
            let nameBytes = Data(entry.fileName.utf8)
            let uncompressed = entry.data
            let crc = crc32(uncompressed)
            let (dosTime, dosDate) = dosDateTime(from: entry.modifiedDate)

            // Compress via raw DEFLATE if smaller than uncompressed; otherwise STORE (method 0).
            let deflated = rawDeflate(uncompressed)
            let useDeflate = deflated != nil && deflated!.count < uncompressed.count
            let payload = useDeflate ? deflated! : uncompressed
            let method: UInt16 = useDeflate ? 8 : 0

            let localHeaderOffset = UInt32(archive.count)
            let compSize = UInt32(payload.count)
            let uncompSize = UInt32(uncompressed.count)
            // Bit 11 (0x0800) = UTF-8 filename & comment encoding
            let flags: UInt16 = 0x0800

            // Local file header (0x04034b50)
            archive.appendUInt32LE(0x04034b50)
            archive.appendUInt16LE(20) // version needed (2.0)
            archive.appendUInt16LE(flags)
            archive.appendUInt16LE(method)
            archive.appendUInt16LE(dosTime)
            archive.appendUInt16LE(dosDate)
            archive.appendUInt32LE(crc)
            archive.appendUInt32LE(compSize)
            archive.appendUInt32LE(uncompSize)
            archive.appendUInt16LE(UInt16(nameBytes.count))
            archive.appendUInt16LE(0) // extra length
            archive.append(nameBytes)
            archive.append(payload)

            // Central directory file header (0x02014b50)
            centralDirectory.appendUInt32LE(0x02014b50)
            centralDirectory.appendUInt16LE(20) // version made by
            centralDirectory.appendUInt16LE(20) // version needed
            centralDirectory.appendUInt16LE(flags)
            centralDirectory.appendUInt16LE(method)
            centralDirectory.appendUInt16LE(dosTime)
            centralDirectory.appendUInt16LE(dosDate)
            centralDirectory.appendUInt32LE(crc)
            centralDirectory.appendUInt32LE(compSize)
            centralDirectory.appendUInt32LE(uncompSize)
            centralDirectory.appendUInt16LE(UInt16(nameBytes.count))
            centralDirectory.appendUInt16LE(0) // extra
            centralDirectory.appendUInt16LE(0) // comment
            centralDirectory.appendUInt16LE(0) // disk start
            centralDirectory.appendUInt16LE(0) // internal attrs
            centralDirectory.appendUInt32LE(0) // external attrs
            centralDirectory.appendUInt32LE(localHeaderOffset)
            centralDirectory.append(nameBytes)

            entryCount += 1
        }

        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(centralDirectory.count)
        archive.append(centralDirectory)

        // End of central directory record (0x06054b50)
        archive.appendUInt32LE(0x06054b50)
        archive.appendUInt16LE(0) // disk number
        archive.appendUInt16LE(0) // disk with CD
        archive.appendUInt16LE(entryCount)
        archive.appendUInt16LE(entryCount)
        archive.appendUInt32LE(cdSize)
        archive.appendUInt32LE(cdOffset)
        archive.appendUInt16LE(0) // comment length

        do {
            try archive.write(to: destinationURL, options: .atomic)
        } catch {
            throw ExportError.zipWriteFailed
        }
    }

    private static func rawDeflate(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        // COMPRESSION_ZLIB in Apple's Compression framework outputs raw RFC 1951 DEFLATE stream!
        let dstCapacity = data.count + max(512, data.count / 10)
        var dst = [UInt8](repeating: 0, count: dstCapacity)
        let written: Int = data.withUnsafeBytes { srcRaw in
            guard let srcPtr = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return dst.withUnsafeMutableBufferPointer { dstPtr in
                guard let dstBase = dstPtr.baseAddress else { return 0 }
                return compression_encode_buffer(
                    dstBase, dstCapacity,
                    srcPtr, data.count,
                    nil, COMPRESSION_ZLIB
                )
            }
        }
        guard written > 0 else { return nil }
        return Data(dst.prefix(written))
    }

    private static let crcTable: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 {
            c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
        }
        return c
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            let idx = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = crcTable[idx] ^ (crc >> 8)
        }
        return crc ^ 0xFFFFFFFF
    }

    private static func dosDateTime(from date: Date) -> (UInt16, UInt16) {
        let cal = Calendar(identifier: .gregorian)
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = max(1980, min(2107, comps.year ?? 2026)) - 1980
        let month = max(1, min(12, comps.month ?? 1))
        let day = max(1, min(31, comps.day ?? 1))
        let hour = max(0, min(23, comps.hour ?? 0))
        let minute = max(0, min(59, comps.minute ?? 0))
        let second = max(0, min(59, comps.second ?? 0)) / 2
        let dosDate = UInt16((year << 9) | (month << 5) | day)
        let dosTime = UInt16((hour << 11) | (minute << 5) | second)
        return (dosTime, dosDate)
    }
}

private extension Data {
    mutating func appendUInt16LE(_ value: UInt16) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendUInt32LE(_ value: UInt32) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
