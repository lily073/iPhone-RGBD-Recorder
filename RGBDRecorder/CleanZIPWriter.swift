import Foundation
import Darwin
import zlib

/// Writes a portable ZIP with the capture files named by this app. The archive has no
/// Finder metadata, AppleDouble sidecars, or `__MACOSX` entries.
enum CleanZIPWriter {
    static let captureFileNames = ["rgb.jpg", "depth_hdis.bin", "depth_hdep.bin", "depth.png",
                                   "depth_calibration.json", "capture.json"]

    static func writeCapture(folder: URL, to destination: URL) throws {
        try writeFiles(names: captureFiles(in: folder), folder: folder, to: destination)
    }

    static func captureFiles(in folder: URL) throws -> [String] {
        let folderName = folder.lastPathComponent
        let manifest = try Data(contentsOf: folder.appendingPathComponent("capture.json"))
        guard let metadata = try JSONSerialization.jsonObject(with: manifest) as? [String: Any],
              let captureID = metadata["capture_id"] as? String,
              UUID(uuidString: captureID) != nil,
              metadata["capture_folder"] as? String == folderName else {
            throw ZIPError.invalidCaptureID
        }
        let names = metadata["followup_capture"] == nil && metadata["rgb_48mp"] == nil
            ? captureFileNames : captureFileNames + ["rgb_48mp.jpg"]
        guard Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)) == Set(names) else {
            throw ZIPError.invalidFileSet
        }
        return names
    }

    static func writeCalibration(folder: URL, to destination: URL) throws {
        try writeFiles(names: calibrationFiles(in: folder), folder: folder, to: destination)
    }

    static func calibrationFiles(in folder: URL) throws -> [String] {
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        let images = names.filter { $0.hasSuffix(".jpg") }
        guard !images.isEmpty else { throw ZIPError.invalidFileSet }
        let folderName = folder.lastPathComponent
        if folderName.hasPrefix("calibration_") {
            let pattern = #"^calibration_(12|48)mp_\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}(?:_(?:[2-9]|[1-9]\d+))?$"#
            let regex = try NSRegularExpression(pattern: pattern)
            let range = NSRange(folderName.startIndex..., in: folderName)
            guard let match = regex.firstMatch(in: folderName, range: range),
                  let resolutionRange = Range(match.range(at: 1), in: folderName) else {
                throw ZIPError.invalidFileSet
            }
            let resolution = folderName[resolutionRange]
            let expected = (1...images.count).map { String(format: "rgb_%@mp_%04d.jpg", String(resolution), $0) }
            guard images == expected else { throw ZIPError.invalidFileSet }
        }
        let mode = images[0].hasPrefix("rgb_12mp_") ? "rgb_12mp_" : "rgb_48mp_"
        guard images.allSatisfy({ $0.hasPrefix(mode) }),
              Set(names) == Set(images.flatMap { [$0, String($0.dropLast(4)) + ".json"] }) else {
            throw ZIPError.invalidFileSet
        }
        for image in images {
            let jsonName = String(image.dropLast(4)) + ".json"
            let data = try Data(contentsOf: folder.appendingPathComponent(jsonName))
            guard let metadata = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  metadata["file"] as? String == image else {
                throw ZIPError.invalidFileSet
            }
        }
        return names
    }

    private static func writeFiles(names: [String], folder: URL, to destination: URL) throws {
        let folderName = folder.lastPathComponent
        guard names.count <= Int(UInt16.max) else { throw ZIPError.tooLarge }
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".pending-zip-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        var committed = false
        defer { if !committed { try? FileManager.default.removeItem(at: temporary) } }
        let output = try FileHandle(forWritingTo: temporary)
        var closed = false
        defer { if !closed { try? output.close() } }
        var position: UInt64 = 0
        var centralDirectory = Data()

        func write(_ data: Data) throws {
            guard position + UInt64(data.count) <= UInt32.max else { throw ZIPError.tooLarge }
            try output.write(contentsOf: data)
            position += UInt64(data.count)
        }

        for name in names {
            let path = folder.appendingPathComponent(name)
            let (size, checksum) = try fileSizeAndCRC(at: path)
            let entryName = "\(folderName)/\(name)"
            let filename = Data(entryName.utf8)
            guard filename.count <= Int(UInt16.max), position <= UInt32.max else {
                throw ZIPError.tooLarge
            }
            let offset = UInt32(position)

            // Local file header; compression method 0 stores the exact file bytes.
            var header = Data()
            header.appendLE(UInt32(0x04034b50))
            header.appendLE(UInt16(20))
            header.appendLE(UInt16(0))
            header.appendLE(UInt16(0))
            header.appendLE(UInt16(0))
            header.appendLE(UInt16(0x0021)) // 1980-01-01, the minimum DOS date.
            header.appendLE(checksum)
            header.appendLE(size)
            header.appendLE(size)
            header.appendLE(UInt16(filename.count))
            header.appendLE(UInt16(0))
            try write(header)
            try write(filename)

            let input = try FileHandle(forReadingFrom: path)
            var copied: UInt64 = 0
            var copiedCRC: uLong = 0
            do {
                try forEachChunk(of: input) { chunk in
                    try write(chunk)
                    copied += UInt64(chunk.count)
                    copiedCRC = updatedCRC(copiedCRC, with: chunk)
                }
                try input.close()
            } catch {
                try? input.close()
                throw error
            }
            guard copied == size, UInt32(truncatingIfNeeded: copiedCRC) == checksum else {
                throw ZIPError.fileChanged
            }

            // Matching central directory entry; no extra fields or comments.
            centralDirectory.appendLE(UInt32(0x02014b50))
            centralDirectory.appendLE(UInt16(20))
            centralDirectory.appendLE(UInt16(20))
            centralDirectory.appendLE(UInt16(0))
            centralDirectory.appendLE(UInt16(0))
            centralDirectory.appendLE(UInt16(0))
            centralDirectory.appendLE(UInt16(0x0021))
            centralDirectory.appendLE(checksum)
            centralDirectory.appendLE(size)
            centralDirectory.appendLE(size)
            centralDirectory.appendLE(UInt16(filename.count))
            centralDirectory.appendLE(UInt16(0))
            centralDirectory.appendLE(UInt16(0))
            centralDirectory.appendLE(UInt16(0))
            centralDirectory.appendLE(UInt16(0))
            centralDirectory.appendLE(UInt32(0))
            centralDirectory.appendLE(offset)
            centralDirectory.append(filename)
        }

        guard centralDirectory.count <= Int(UInt32.max) else { throw ZIPError.tooLarge }
        let directoryOffset = UInt32(position)
        let directorySize = UInt32(centralDirectory.count)
        try write(centralDirectory)
        var end = Data()
        end.appendLE(UInt32(0x06054b50))
        end.appendLE(UInt16(0))
        end.appendLE(UInt16(0))
        end.appendLE(UInt16(names.count))
        end.appendLE(UInt16(names.count))
        end.appendLE(directorySize)
        end.appendLE(directoryOffset)
        end.appendLE(UInt16(0))
        try write(end)
        try output.synchronize()
        try output.close()
        closed = true
        guard rename(temporary.path, destination.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        committed = true
    }

    private static let chunkSize = 1024 * 1024

    private static func fileSizeAndCRC(at path: URL) throws -> (UInt32, UInt32) {
        let input = try FileHandle(forReadingFrom: path)
        defer { try? input.close() }
        var size: UInt64 = 0
        var crc: uLong = 0
        try forEachChunk(of: input) { chunk in
            size += UInt64(chunk.count)
            guard size <= UInt32.max else { throw ZIPError.tooLarge }
            crc = updatedCRC(crc, with: chunk)
        }
        return (UInt32(size), UInt32(truncatingIfNeeded: crc))
    }

    /// Reads one chunk per autorelease pool so a long loop on a GCD queue keeps only one chunk alive.
    private static func forEachChunk(of input: FileHandle, _ body: (Data) throws -> Void) throws {
        while try autoreleasepool(invoking: { () throws -> Bool in
            guard let chunk = try input.read(upToCount: chunkSize), !chunk.isEmpty else { return false }
            try body(chunk)
            return true
        }) {}
    }

    private static func updatedCRC(_ current: uLong, with data: Data) -> uLong {
        data.withUnsafeBytes { bytes in
            zlib.crc32(current, bytes.bindMemory(to: Bytef.self).baseAddress, uInt(bytes.count))
        }
    }
}

private enum ZIPError: LocalizedError {
    case invalidCaptureID, invalidFileSet, tooLarge, fileChanged
    var errorDescription: String? {
        switch self {
        case .invalidCaptureID: return "撮影IDとフォルダ名が一致しません"
        case .invalidFileSet: return "撮影ファイルの構成が一致しません"
        case .tooLarge: return "ZIPの最大サイズを超えました"
        case .fileChanged: return "ZIP作成中に撮影ファイルが変わりました"
        }
    }
}

private extension Data {
    mutating func appendLE(_ value: UInt16) {
        append(UInt8(truncatingIfNeeded: value))
        append(UInt8(truncatingIfNeeded: value >> 8))
    }
    mutating func appendLE(_ value: UInt32) {
        append(UInt8(truncatingIfNeeded: value))
        append(UInt8(truncatingIfNeeded: value >> 8))
        append(UInt8(truncatingIfNeeded: value >> 16))
        append(UInt8(truncatingIfNeeded: value >> 24))
    }
}
