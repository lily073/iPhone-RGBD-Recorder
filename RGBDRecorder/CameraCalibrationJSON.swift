import Foundation
import AVFoundation

/// Serializes Apple's per-shot camera calibration (K, reference size, distortion center and LUTs).
/// Used for `depth_calibration.json` and for the `apple_calibration` section of 12MP calibration JSON.
func calibrationJSON(_ calibration: AVCameraCalibrationData, appliesTo: Any) throws -> [String: Any] {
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
    return ["applies_to": appliesTo,
            "intrinsic_matrix_column_major": matrix.map(Double.init),
            "intrinsic_matrix_reference_dimensions": ["width": calibration.intrinsicMatrixReferenceDimensions.width,
                                                       "height": calibration.intrinsicMatrixReferenceDimensions.height],
            "lens_distortion_center": ["x": Double(calibration.lensDistortionCenter.x),
                                       "y": Double(calibration.lensDistortionCenter.y)],
            "lens_distortion_lookup_table": try table(calibration.lensDistortionLookupTable),
            "inverse_lens_distortion_lookup_table": try table(calibration.inverseLensDistortionLookupTable)]
}
