import CoreMotion
import Foundation

/// Keeps the last 30 seconds of IMU gravity samples so a photo can be paired with
/// the sample closest to its exposure time. Gravity is auxiliary: a missing sample
/// is recorded as unavailable and never fails a capture.
final class MotionRecorder {
    private let manager = CMMotionManager()
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "RGBDRecorder.motion"
        queue.maxConcurrentOperationCount = 1
        return queue
    }()
    private let lock = NSLock()
    private var samples: [(time: TimeInterval, gravity: CMAcceleration)] = [] // Guarded by lock.

    private static let updateInterval = 0.01
    // ProRAW processing can finish several seconds after exposure.
    private static let retainedSeconds = 30.0
    private static let maxSampleOffset = 0.1

    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = Self.updateInterval
        manager.startDeviceMotionUpdates(to: queue) { [weak self] motion, _ in
            guard let self, let motion else { return }
            self.lock.lock()
            self.samples.append((motion.timestamp, motion.gravity))
            let oldest = motion.timestamp - Self.retainedSeconds
            if let first = self.samples.firstIndex(where: { $0.time >= oldest }), first > 0 {
                self.samples.removeFirst(first)
            }
            self.lock.unlock()
        }
    }

    /// `hostTime` is the photo time on the host clock, which CoreMotion timestamps also use.
    func gravityRecord(atHostTime hostTime: TimeInterval?) -> [String: Any] {
        var record: [String: Any] = ["source": "CMDeviceMotion.gravity"]
        guard manager.isDeviceMotionAvailable else {
            record["available"] = false
            record["reason"] = "device_motion_unavailable"
            return record
        }
        guard let hostTime, hostTime.isFinite else {
            record["available"] = false
            record["reason"] = "photo_timestamp_invalid"
            return record
        }
        lock.lock()
        let nearest = samples.min { abs($0.time - hostTime) < abs($1.time - hostTime) }
        lock.unlock()
        guard let nearest, abs(nearest.time - hostTime) <= Self.maxSampleOffset else {
            record["available"] = false
            record["reason"] = "no_sample_within_\(Self.maxSampleOffset)s"
            return record
        }
        let g = nearest.gravity
        record["available"] = true
        record["unit"] = "g"
        record["sample_offset_seconds"] = nearest.time - hostTime
        record["device_frame"] = [g.x, g.y, g.z]
        record["device_frame_definition"] =
            "CoreMotion device axes: +x right edge, +y top edge, +z out of the screen (portrait, screen facing the user)"
        // Exif orientation 6 for portrait shots means the unrotated raster's +x points to the
        // device bottom and +y to the device left (seen from the back camera), so
        // camera = (-device.y, -device.x, -device.z). The mapping is fixed by the sensor mounting;
        // device captures with Exif 1, 3 and 6 confirmed it against the saved rasters.
        record["camera_frame"] = [-g.y, -g.x, -g.z]
        record["camera_frame_definition"] =
            "Sensor-native back-camera raster axes: +x right (column), +y down (row), +z along the optical axis toward the scene; derived from device_frame as (-y, -x, -z); independent of Exif orientation; same frame as the unrotated calibration. Map to an image's pixels with its applied_exif_orientation (see validation_status.gravity_camera_frame_alignment)"
        return record
    }
}
