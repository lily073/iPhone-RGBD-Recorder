import Foundation

/// Writes a portable ZIP with the capture files named by this app. The archive has no
/// Finder metadata, AppleDouble sidecars, or `__MACOSX` entries.
enum CleanZIPWriter {
    private static let legacyNames = ["rgb.jpg", "depth.png", "depth_calibration.json", "capture.json"]
    private static let rawNames = ["rgb.jpg", "depth_hdis.bin", "depth_hdep.bin", "depth.png",
                                   "depth_calibration.json", "capture.json"]
    private static let olderRawNames = ["rgb.jpg", "depth_hdis.bin", "depth_hdep.bin", "depth.png",
                                        "depth_native_calibration.json", "depth_calibration.json", "capture.json"]

    static func writeCapture(folder: URL, to destination: URL) throws {
        let folderName = folder.lastPathComponent
        let manifest = try Data(contentsOf: folder.appendingPathComponent("capture.json"))
        guard let metadata = try JSONSerialization.jsonObject(with: manifest) as? [String: Any],
              let captureID = metadata["capture_id"] as? String,
              UUID(uuidString: captureID) != nil,
              (metadata["capture_folder"] as? String ?? captureID) == folderName else {
            throw ZIPError.invalidCaptureID
        }
        let hasRawDepth = metadata["depth_hdis"] != nil || metadata["depth_hdep"] != nil
        guard !hasRawDepth || (metadata["depth_hdis"] != nil && metadata["depth_hdep"] != nil) else {
            throw ZIPError.incompleteRawDepth
        }
        let names = !hasRawDepth ? legacyNames :
            (metadata["depth_native_calibration_file"] != nil ? olderRawNames : rawNames)
        var archive = Data()
        var centralDirectory = Data()

        for name in names {
            let path = folder.appendingPathComponent(name)
            let contents = try Data(contentsOf: path)
            let entryName = "\(folderName)/\(name)"
            let filename = Data(entryName.utf8)
            guard contents.count <= Int(UInt32.max), filename.count <= Int(UInt16.max),
                  archive.count <= Int(UInt32.max) else { throw ZIPError.tooLarge }
            let size = UInt32(contents.count)
            let checksum = crc32(contents)
            let offset = UInt32(archive.count)

            // Local file header; compression method 0 stores the exact file bytes.
            archive.appendLE(UInt32(0x04034b50))
            archive.appendLE(UInt16(20))
            archive.appendLE(UInt16(0))
            archive.appendLE(UInt16(0))
            archive.appendLE(UInt16(0))
            archive.appendLE(UInt16(0x0021)) // 1980-01-01, the minimum DOS date.
            archive.appendLE(checksum)
            archive.appendLE(size)
            archive.appendLE(size)
            archive.appendLE(UInt16(filename.count))
            archive.appendLE(UInt16(0))
            archive.append(filename)
            archive.append(contents)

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

        guard archive.count <= Int(UInt32.max), centralDirectory.count <= Int(UInt32.max),
              archive.count + centralDirectory.count <= Int(UInt32.max) else { throw ZIPError.tooLarge }
        let directoryOffset = UInt32(archive.count)
        let directorySize = UInt32(centralDirectory.count)
        archive.append(centralDirectory)
        archive.appendLE(UInt32(0x06054b50))
        archive.appendLE(UInt16(0))
        archive.appendLE(UInt16(0))
        archive.appendLE(UInt16(names.count))
        archive.appendLE(UInt16(names.count))
        archive.appendLE(directorySize)
        archive.appendLE(directoryOffset)
        archive.appendLE(UInt16(0))
        try archive.write(to: destination, options: .atomic)
    }

    private static let crcTable: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)
        for _ in 0..<8 { value = (value >> 1) ^ ((value & 1) == 1 ? 0xEDB88320 : 0) }
        return value
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var value: UInt32 = 0xFFFFFFFF
        for byte in data { value = (value >> 8) ^ crcTable[Int((value ^ UInt32(byte)) & 0xFF)] }
        return value ^ 0xFFFFFFFF
    }
}

private enum ZIPError: LocalizedError {
    case invalidCaptureID, incompleteRawDepth, tooLarge
    var errorDescription: String? {
        switch self {
        case .invalidCaptureID: return "撮影IDとフォルダ名が一致しません"
        case .incompleteRawDepth: return "生Depthのファイル構成が不完全です"
        case .tooLarge: return "ZIPの最大サイズを超えました"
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
