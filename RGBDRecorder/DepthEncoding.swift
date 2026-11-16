import Foundation
import AVFoundation
import ImageIO

struct ProcessedDepth {
    let rawDepth: AVDepthData
    let metricDepth: AVDepthData
    let hdis: Data
    let hdep: Data
    let png: Data
    let nativeWidth: Int
    let nativeHeight: Int
    let width: Int
    let height: Int
    let invalidCount: Int
    let outOfRangeCount: Int
    let nativeCalibrationJSON: [String: Any]
    let pngCalibrationJSON: [String: Any]
}

func processDepth(photo: AVCapturePhoto, orientation: Int, id: String) throws -> ProcessedDepth {
    guard let rawDepth = photo.depthData,
          CVPixelBufferGetWidth(rawDepth.depthDataMap) > 0,
          CVPixelBufferGetHeight(rawDepth.depthDataMap) > 0,
          let nativeCalibration = rawDepth.cameraCalibrationData else {
        throw RecorderError.message("有効なDepthまたはDepth較正がありません")
    }
    guard rawDepth.depthDataType == kCVPixelFormatType_DisparityFloat16 else {
        throw RecorderError.message("受信Depthがhdisではありません: \(fourCC(rawDepth.depthDataType))")
    }
    let nativeWidth = CVPixelBufferGetWidth(rawDepth.depthDataMap)
    let nativeHeight = CVPixelBufferGetHeight(rawDepth.depthDataMap)
    let hdis = try packedFloat16(rawDepth.depthDataMap, type: kCVPixelFormatType_DisparityFloat16)
    let target = kCVPixelFormatType_DepthFloat16
    guard rawDepth.availableDepthDataTypes.contains(target) else {
        throw RecorderError.message("受信したDepthをhdepへ変換できません")
    }
    let metricDepth = rawDepth.converting(toDepthDataType: target)
    guard metricDepth.depthDataType == target,
          CVPixelBufferGetWidth(metricDepth.depthDataMap) == nativeWidth,
          CVPixelBufferGetHeight(metricDepth.depthDataMap) == nativeHeight else {
        throw RecorderError.message("hdepへの変換結果が不正です")
    }
    let hdep = try packedFloat16(metricDepth.depthDataMap, type: target)
    guard let exifOrientation = CGImagePropertyOrientation(rawValue: UInt32(orientation)) else {
        throw RecorderError.message("Exif向きをDepthへ適用できません")
    }
    // AVDepthData transforms both the map and its calibration. The JPEG bytes stay untouched;
    // its Exif tag was set by the photo connection at shutter time.
    let orientedDepth = metricDepth.applyingExifOrientation(exifOrientation)
    guard let calibration = orientedDepth.cameraCalibrationData else {
        throw RecorderError.message("向き変換後のDepth較正がありません")
    }
    guard orientedDepth.depthDataType == target else { throw RecorderError.message("向き変換後のDepth形式が不正です") }
    let pixels = try depthMillimeters(orientedDepth.depthDataMap, type: target)
    guard pixels.values.contains(where: { $0 != 0 }) else {
        throw RecorderError.message("有効なDepth画素がありません")
    }
    let width = CVPixelBufferGetWidth(orientedDepth.depthDataMap)
    let height = CVPixelBufferGetHeight(orientedDepth.depthDataMap)
    let png = try encodeGray16(pixels.values, width: width, height: height)
    try verifyGray16(png, expected: pixels.values, width: width, height: height)

    var nativeCalibrationJSON = try calibrationJSON(nativeCalibration, id: id)
    nativeCalibrationJSON["applies_to"] = ["depth_hdis.bin", "depth_hdep.bin"]
    nativeCalibrationJSON.removeValue(forKey: "capture_id")
    nativeCalibrationJSON.removeValue(forKey: "source")
    var pngCalibrationJSON = try calibrationJSON(calibration, id: id)
    pngCalibrationJSON.removeValue(forKey: "capture_id")
    pngCalibrationJSON.removeValue(forKey: "source")
    return ProcessedDepth(rawDepth: rawDepth, metricDepth: metricDepth,
                          hdis: hdis, hdep: hdep, png: png,
                          nativeWidth: nativeWidth, nativeHeight: nativeHeight,
                          width: width, height: height,
                          invalidCount: pixels.invalidCount, outOfRangeCount: pixels.outOfRangeCount,
                          nativeCalibrationJSON: nativeCalibrationJSON,
                          pngCalibrationJSON: pngCalibrationJSON)
}

private func packedFloat16(_ map: CVPixelBuffer, type: OSType) throws -> Data {
    let width = CVPixelBufferGetWidth(map), height = CVPixelBufferGetHeight(map)
    guard width > 0, height > 0, CVPixelBufferGetPixelFormatType(map) == type,
          CVPixelBufferGetBytesPerRow(map) >= width * 2 else {
        throw RecorderError.message("Float16 Depth画素形式が不正です")
    }
    guard CVPixelBufferLockBaseAddress(map, .readOnly) == kCVReturnSuccess else {
        throw RecorderError.message("Float16 Depth画素をロックできません")
    }
    defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(map) else {
        throw RecorderError.message("Float16 Depth画素を読めません")
    }
    let stride = CVPixelBufferGetBytesPerRow(map)
    var data = Data(capacity: width * height * 2)
    for y in 0..<height {
        let row = base.advanced(by: y * stride)
        for x in 0..<width {
            let bits = row.load(fromByteOffset: x * 2, as: UInt16.self)
            data.append(UInt8(truncatingIfNeeded: bits))
            data.append(UInt8(truncatingIfNeeded: bits >> 8))
        }
    }
    return data
}

private func depthMillimeters(_ map: CVPixelBuffer, type: OSType) throws -> (values: [UInt16], invalidCount: Int, outOfRangeCount: Int) {
    let width = CVPixelBufferGetWidth(map), height = CVPixelBufferGetHeight(map)
    guard width > 0, height > 0, type == kCVPixelFormatType_DepthFloat16,
          CVPixelBufferGetPixelFormatType(map) == type,
          CVPixelBufferGetBytesPerRow(map) >= width * 2 else {
        throw RecorderError.message("Depth画素形式が不正です")
    }
    guard CVPixelBufferLockBaseAddress(map, .readOnly) == kCVReturnSuccess else {
        throw RecorderError.message("Depth画素をロックできません")
    }
    defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(map) else { throw RecorderError.message("Depth画素を読めません") }
    let stride = CVPixelBufferGetBytesPerRow(map)
    var values = [UInt16](repeating: 0, count: width * height)
    var invalid = 0, outOfRange = 0
    for y in 0..<height {
        let row = base.advanced(by: y * stride)
        for x in 0..<width {
            let z = Float(Float16(bitPattern: row.load(fromByteOffset: x * 2, as: UInt16.self)))
            guard z.isFinite, z > 0 else { invalid += 1; continue }
            let mm = (Double(z) * 1000).rounded()
            guard mm >= 1, mm <= 65535 else { outOfRange += 1; continue }
            values[y * width + x] = UInt16(mm)
        }
    }
    return (values, invalid, outOfRange)
}

private func encodeGray16(_ values: [UInt16], width: Int, height: Int) throws -> Data {
    var bytes = Data(capacity: values.count * 2)
    for value in values { bytes.append(UInt8(value >> 8)); bytes.append(UInt8(value & 0xff)) }
    guard let provider = CGDataProvider(data: bytes as CFData),
          let image = CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 16,
                              bytesPerRow: width * 2, space: CGColorSpaceCreateDeviceGray(),
                              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue).union(.byteOrder16Big),
                              provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
          let result = CFDataCreateMutable(nil, 0),
          let destination = CGImageDestinationCreateWithData(result, "public.png" as CFString, 1, nil) else {
        throw RecorderError.message("16-bit PNGを作成できません")
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { throw RecorderError.message("PNGエンコードに失敗しました") }
    return result as Data
}

private func verifyGray16(_ png: Data, expected: [UInt16], width: Int, height: Int) throws {
    guard let source = CGImageSourceCreateWithData(png as CFData, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
          image.width == width, image.height == height,
          image.bitsPerComponent == 16, image.bitsPerPixel == 16,
          image.colorSpace?.model == .monochrome else {
        throw RecorderError.message("PNGの16-bit単チャンネル読み戻しに失敗しました")
    }
    var readback = [UInt16](repeating: 0, count: expected.count)
    let ok = readback.withUnsafeMutableBytes { buffer -> Bool in
        guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                      bitsPerComponent: 16, bytesPerRow: width * 2,
                                      space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue).union(.byteOrder16Big).rawValue) else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }
    guard ok else { throw RecorderError.message("PNGを再読できません") }
    // The bitmap context uses big-endian storage; compare serialized bytes to avoid host-endian ambiguity.
    let actual = readback.withUnsafeBytes { Data($0) }
    var wanted = Data(capacity: expected.count * 2)
    for value in expected { wanted.append(UInt8(value >> 8)); wanted.append(UInt8(value & 0xff)) }
    guard actual == wanted else { throw RecorderError.message("PNGの画素値が読み戻しで変化しました") }
}

private func calibrationJSON(_ calibration: AVCameraCalibrationData, id: String) throws -> [String: Any] {
    func table(_ data: Data?) throws -> [Double] {
        guard let data, !data.isEmpty, data.count % MemoryLayout<Float>.size == 0 else {
            throw RecorderError.message("歪みLUTが欠けているか不正です")
        }
        let values = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        guard values.allSatisfy(\.isFinite) else { throw RecorderError.message("歪みLUTに非有限値があります") }
        return values.map(Double.init)
    }
    let k = calibration.intrinsicMatrix
    let matrix = [k.columns.0.x, k.columns.0.y, k.columns.0.z,
                  k.columns.1.x, k.columns.1.y, k.columns.1.z,
                  k.columns.2.x, k.columns.2.y, k.columns.2.z]
    guard matrix.allSatisfy(\.isFinite), calibration.lensDistortionCenter.x.isFinite,
          calibration.lensDistortionCenter.y.isFinite else { throw RecorderError.message("Depth較正に非有限値があります") }
    return ["capture_id": id, "applies_to": "depth.png",
            "source": "AVDepthData.cameraCalibrationData",
            "intrinsic_matrix_column_major": matrix.map(Double.init),
            "intrinsic_matrix_reference_dimensions": ["width": calibration.intrinsicMatrixReferenceDimensions.width,
                                                       "height": calibration.intrinsicMatrixReferenceDimensions.height],
            "lens_distortion_center": ["x": Double(calibration.lensDistortionCenter.x),
                                       "y": Double(calibration.lensDistortionCenter.y)],
            "lens_distortion_lookup_table": try table(calibration.lensDistortionLookupTable),
            "inverse_lens_distortion_lookup_table": try table(calibration.inverseLensDistortionLookupTable)]
}

