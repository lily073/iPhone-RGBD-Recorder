#!/usr/bin/env python3
"""Verify a new RGBDRecorder capture folder or its transfer ZIP using Python 3."""

import argparse
import json
import math
import re
import struct
import zipfile
import zlib
from pathlib import Path


FILES = {
    "rgb.jpg",
    "depth_hdis.bin",
    "depth_hdep.bin",
    "depth.png",
    "depth_calibration.json",
    "capture.json",
}


def png_pixels(data):
    assert data.startswith(b"\x89PNG\r\n\x1a\n"), "Invalid PNG signature"
    offset, chunks, image = 8, [], bytearray()
    while offset < len(data):
        length = struct.unpack_from(">I", data, offset)[0]
        kind = data[offset + 4:offset + 8]
        payload = data[offset + 8:offset + 8 + length]
        crc = struct.unpack_from(">I", data, offset + 8 + length)[0]
        assert zlib.crc32(kind + payload) == crc, f"Invalid PNG {kind!r} CRC"
        chunks.append((kind, payload))
        offset += 12 + length
        if kind == b"IEND":
            break
    assert offset == len(data) and chunks[0][0] == b"IHDR" and chunks[-1][0] == b"IEND"
    width, height, depth, color, compression, filtering, interlace = struct.unpack(">IIBBBBB", chunks[0][1])
    assert width > 0 and height > 0 and (depth, color, compression, filtering, interlace) == (16, 0, 0, 0, 0)
    raw = zlib.decompress(b"".join(payload for kind, payload in chunks if kind == b"IDAT"))
    stride = width * 2
    assert len(raw) == height * (stride + 1), "Invalid PNG image data length"
    previous = bytearray(stride)
    for y in range(height):
        start = y * (stride + 1)
        filter_type = raw[start]
        assert filter_type in range(5), "Invalid PNG row filter"
        row = bytearray(raw[start + 1:start + 1 + stride])
        for i in range(stride):
            left = row[i - 2] if i >= 2 else 0
            above = previous[i]
            upper_left = previous[i - 2] if i >= 2 else 0
            if filter_type == 1:
                predictor = left
            elif filter_type == 2:
                predictor = above
            elif filter_type == 3:
                predictor = (left + above) // 2
            elif filter_type == 4:
                p = left + above - upper_left
                distances = (abs(p - left), abs(p - above), abs(p - upper_left))
                predictor = (left, above, upper_left)[distances.index(min(distances))]
            else:
                predictor = 0
            row[i] = (row[i] + predictor) & 255
        image.extend(row)
        previous = row
    return width, height, list(struct.unpack(f">{width * height}H", image))


def oriented_xy(x, y, width, height, orientation):
    return {
        1: (x, y), 2: (width - 1 - x, y),
        3: (width - 1 - x, height - 1 - y), 4: (x, height - 1 - y),
        5: (y, x), 6: (height - 1 - y, x),
        7: (height - 1 - y, width - 1 - x), 8: (y, width - 1 - x),
    }[orientation]


# Processed JPEGs keep the sensor-native raster. Early v2 captures on 2026-11-17 recorded
# null before device checks confirmed this; later captures record 1.
PROCESSED_APPLIED_ORIENTATIONS = (None, 1)
# Back-camera capture rotation angle -> Exif orientation of the photo it produces.
ROTATION_ANGLE_EXIF = {0: 1, 90: 6, 180: 3, 270: 8}
ORIENTATION_LOCK_ANGLES = {"landscape": 0, "portrait": 90}


def check_orientation_lock(record, source_orientation):
    """Checks orientation_lock and capture_rotation_angle_degrees (absent in early v3 data)."""
    if "orientation_lock" not in record:
        assert "capture_rotation_angle_degrees" not in record
        return
    lock = record["orientation_lock"]
    assert lock in ("landscape", "portrait", "auto"), lock
    if "capture_rotation_angle_degrees" not in record:
        return
    angle = record["capture_rotation_angle_degrees"]
    assert angle in ROTATION_ANGLE_EXIF, angle
    assert ROTATION_ANGLE_EXIF[angle] == source_orientation, (angle, source_orientation)
    if lock in ORIENTATION_LOCK_ANGLES:
        assert angle == ORIENTATION_LOCK_ANGLES[lock], (lock, angle)
GRAVITY_ALIGNMENT_STATUSES = ("unverified", "verified_exif_1_3_6")


def check_oriented_calibration(unrotated, oriented, orientation):
    """Compare the Exif-oriented calibration with the unrotated one for orientations checked on device."""
    width = unrotated["intrinsic_matrix_reference_dimensions"]["width"]
    height = unrotated["intrinsic_matrix_reference_dimensions"]["height"]
    fx, _, _, _, fy, _, cx, cy, _ = unrotated["intrinsic_matrix_column_major"]
    dx, dy = unrotated["lens_distortion_center"]["x"], unrotated["lens_distortion_center"]["y"]
    expected = {
        1: ((width, height), (fx, fy, cx, cy), (dx, dy)),
        3: ((width, height), (fx, fy, width - cx, height - cy), (width - dx, height - dy)),
        6: ((height, width), (fy, fx, height - cy, cx), (height - dy, dx)),
    }.get(orientation)
    if expected is None:
        print(f"Oriented calibration: Exif {orientation} transform not checked on device")
        return
    (ref_w, ref_h), (efx, efy, ecx, ecy), (edx, edy) = expected
    dims = oriented["intrinsic_matrix_reference_dimensions"]
    assert (dims["width"], dims["height"]) == (ref_w, ref_h), "Oriented calibration size does not match Exif"
    ofx, o1, o2, o3, ofy, o5, ocx, ocy, o8 = oriented["intrinsic_matrix_column_major"]
    assert (o1, o2, o3, o5, o8) == (0, 0, 0, 0, 1)
    for actual, wanted in ((ofx, efx), (ofy, efy), (ocx, ecx), (ocy, ecy),
                           (oriented["lens_distortion_center"]["x"], edx),
                           (oriented["lens_distortion_center"]["y"], edy)):
        assert math.isclose(actual, wanted, abs_tol=0.01), "Oriented calibration does not match Exif"
    for name in ("lens_distortion_lookup_table", "inverse_lens_distortion_lookup_table"):
        assert oriented[name] == unrotated[name], f"Oriented {name} differs"


def check_calibration(calibration):
    matrix = calibration["intrinsic_matrix_column_major"]
    assert len(matrix) == 9 and all(math.isfinite(v) for v in matrix)
    dimensions = calibration["intrinsic_matrix_reference_dimensions"]
    assert dimensions["width"] > 0 and dimensions["height"] > 0
    center = calibration["lens_distortion_center"]
    assert math.isfinite(center["x"]) and math.isfinite(center["y"])
    for name in ("lens_distortion_lookup_table", "inverse_lens_distortion_lookup_table"):
        values = calibration[name]
        assert values and all(math.isfinite(v) for v in values)


def check_gravity(manifest):
    gravity = manifest.get("gravity")
    if gravity is None:
        print("Gravity: not recorded (capture predates gravity recording)")
        return
    assert gravity["source"] == "CMDeviceMotion.gravity"
    if not gravity["available"]:
        assert gravity["reason"], "Unavailable gravity needs a reason"
        print(f"Gravity: unavailable ({gravity['reason']})")
        return
    assert gravity["unit"] == "g"
    assert abs(gravity["sample_offset_seconds"]) <= 0.1
    device, camera = gravity["device_frame"], gravity["camera_frame"]
    assert len(device) == len(camera) == 3 and all(math.isfinite(v) for v in device + camera)
    assert abs(math.hypot(*device) - 1) < 0.05, "Gravity is not a unit vector"
    assert camera == [-device[1], -device[0], -device[2]], "Camera-frame gravity does not match device frame"
    tilt = math.degrees(math.acos(max(-1.0, min(1.0, -camera[2] / math.hypot(*camera)))))
    print(f"Gravity (camera frame): {[round(v, 4) for v in camera]}; "
          f"optical axis is {tilt:.1f} deg from straight up; "
          f"sample offset {gravity['sample_offset_seconds'] * 1000:.1f} ms")


def check_lens_position(value):
    assert math.isfinite(value) and 0 <= value <= 1, "Lens position must be in 0...1"


def check_high_resolution(high, data):
    assert high["width"] * high["height"] >= 45_000_000
    assert high["source_method"] in ("processed_jpeg", "proraw_derived_jpeg")
    if "lens_correction" in high:
        assert high["lens_correction"] == (
            "disabled" if high["source_method"] == "proraw_derived_jpeg" else "system_processed")
    if "zoom_factor_at_request" in high:
        assert math.isfinite(high["zoom_factor_at_request"]) and high["zoom_factor_at_request"] >= 1
    if "lens_position_at_request" in high:
        check_lens_position(high["lens_position_at_request"])
    assert data.startswith(b"\xff\xd8") and data.endswith(b"\xff\xd9")
    assert jpeg_info(data, allow_missing_orientation=high["source_method"] == "proraw_derived_jpeg") == (
        (high["width"], high["height"]), high["exif_orientation"] or 1)
    if "applied_exif_orientation" in high:
        if high["source_method"] == "processed_jpeg":
            assert high["applied_exif_orientation"] in PROCESSED_APPLIED_ORIENTATIONS
            assert high["width"] > high["height"], "Processed JPEG raster is not sensor-native"
        else:
            assert high["applied_exif_orientation"] in range(1, 9)


def jpeg_info(data, allow_missing_orientation=False):
    offset, dimensions, orientation = 2, None, None
    while offset < len(data) - 1:
        assert data[offset] == 0xff, "Invalid JPEG marker"
        while data[offset] == 0xff:
            offset += 1
        marker = data[offset]
        offset += 1
        if marker in (0xd9, 0xda):
            break
        if marker in range(0xd0, 0xd8) or marker == 0x01:
            continue
        length = struct.unpack_from(">H", data, offset)[0]
        assert length >= 2 and offset + length <= len(data), "Invalid JPEG segment"
        segment = data[offset + 2:offset + length]
        if marker in (0xc0, 0xc1, 0xc2, 0xc3, 0xc5, 0xc6, 0xc7,
                      0xc9, 0xca, 0xcb, 0xcd, 0xce, 0xcf):
            dimensions = (struct.unpack_from(">H", segment, 3)[0],
                          struct.unpack_from(">H", segment, 1)[0])
        if marker == 0xe1 and segment.startswith(b"Exif\0\0"):
            tiff = segment[6:]
            endian = {b"II": "<", b"MM": ">"}.get(tiff[:2])
            assert endian and struct.unpack_from(endian + "H", tiff, 2)[0] == 42
            ifd = struct.unpack_from(endian + "I", tiff, 4)[0]
            count = struct.unpack_from(endian + "H", tiff, ifd)[0]
            for i in range(count):
                entry = ifd + 2 + i * 12
                tag, value_type, value_count = struct.unpack_from(endian + "HHI", tiff, entry)
                if tag == 0x0112:
                    assert value_type == 3 and value_count == 1
                    orientation = struct.unpack_from(endian + "H", tiff, entry + 8)[0]
        offset += length
    assert dimensions and (orientation in range(1, 9) or
                           (allow_missing_orientation and orientation is None)), "JPEG dimensions or Exif orientation missing"
    if orientation is None:
        orientation = 1
    return dimensions, orientation


def verify(read, names, folder_name):
    manifest = json.loads(read("capture.json"))
    if manifest.get("schema_version") in (2, 3):
        return verify_versioned(read, names, folder_name, manifest)
    assert "schema_version" not in manifest, "Unsupported capture schema"
    expected_files = FILES | ({"rgb_48mp.jpg"} if "rgb_48mp" in manifest else set())
    assert set(names) == expected_files, f"Unexpected files: {sorted(set(names) ^ expected_files)}"
    assert manifest["capture_folder"] == folder_name
    capture_id = manifest["capture_id"]

    rgb = read("rgb.jpg")
    assert rgb.startswith(b"\xff\xd8") and rgb.endswith(b"\xff\xd9"), "Invalid JPEG"
    assert manifest["rgb"]["file"] == "rgb.jpg"
    orientation = manifest["rgb"]["exif_orientation"]
    assert orientation in range(1, 9)
    assert jpeg_info(rgb) == ((manifest["rgb"]["width"], manifest["rgb"]["height"]), orientation)
    if "lens_correction" in manifest["rgb"]:
        assert manifest["rgb"]["lens_correction"] == "system_processed"
    if "lens_position_at_request" in manifest["rgb"]:
        check_lens_position(manifest["rgb"]["lens_position_at_request"])
    if "rgb_48mp" in manifest:
        high = manifest["rgb_48mp"]
        assert high["file"] == "rgb_48mp.jpg"
        assert high["depth_alignment"] == "unverified_separate_capture"
        assert high["requested_at_utc"] > manifest["captured_at_utc"]
        check_high_resolution(high, read("rgb_48mp.jpg"))
        if "gravity" in high:
            check_gravity({"gravity": high["gravity"]})
        if "seconds_after_rgb_capture" in high:
            assert "captured_host_time_seconds" in manifest
            assert math.isclose(high["seconds_after_rgb_capture"],
                                high["captured_host_time_seconds"] - manifest["captured_host_time_seconds"],
                                abs_tol=0.001)
            assert high["seconds_after_rgb_capture"] > 0
        print(f"Follow-up RGB: {high['width']}x{high['height']}")
    assert manifest["depth"]["applied_exif_orientation"] == orientation
    assert manifest["depth_calibration_file"] == "depth_calibration.json"

    samples = {}
    for key, fourcc, unit in (("depth_hdis", "hdis", "inverse_meters"),
                              ("depth_hdep", "hdep", "meters")):
        info = manifest[key]
        assert info["fourcc"] == fourcc and info["unit"] == unit
        assert info["sample_type"] == "float16"
        assert info["byte_order"] == "little_endian"
        assert info["row_layout"] == "packed_no_padding"
        assert info["coordinate_system"] == "native_depth_map_unrotated"
        assert info["calibration_file"] == "depth_calibration.json"
        assert info["calibration_section"] == "native"
        width, height = info["width"], info["height"]
        assert isinstance(width, int) and isinstance(height, int) and width > 0 and height > 0
        assert info["file"] == f"depth_{fourcc}.bin"
        data = read(info["file"])
        assert len(data) == width * height * 2, f"Wrong byte count for {info['file']}"
        samples[fourcc] = [value for (value,) in struct.iter_unpack("<e", data)]
        valid = sum(math.isfinite(value) and value > 0 for value in samples[fourcc])
        assert valid > 0, f"No valid {fourcc} pixels"
        print(f"{fourcc}: {width}x{height}, {valid}/{width * height} finite positive pixels")

    assert (manifest["depth_hdis"]["width"], manifest["depth_hdis"]["height"]) == (
        manifest["depth_hdep"]["width"], manifest["depth_hdep"]["height"])
    assert manifest["depth_hdep"]["converted_from"] == "depth_hdis.bin"
    assert manifest["depth"]["source_fourcc"] == "hdis"
    assert manifest["depth"]["converted_fourcc"] == "hdep"

    assert manifest["depth"]["file"] == "depth.png"
    assert manifest["depth"]["encoding"] == "png_gray16" and manifest["depth"]["unit"] == "mm"
    assert manifest["depth"]["invalid_value"] == 0
    png_width, png_height, png_values = png_pixels(read("depth.png"))
    assert (png_width, png_height) == (manifest["depth"]["width"], manifest["depth"]["height"])
    native_width, native_height = manifest["depth_hdep"]["width"], manifest["depth_hdep"]["height"]
    expected_size = ((native_height, native_width) if orientation >= 5 else
                     (native_width, native_height))
    assert (png_width, png_height) == expected_size, "Depth dimensions do not match Exif rotation"
    assert any(png_values), "Depth PNG has no valid pixels"
    invalid = outside = 0
    for index, value in enumerate(samples["hdep"]):
        if not math.isfinite(value) or value <= 0:
            expected = 0
            invalid += 1
        else:
            mm = math.floor(value * 1000 + 0.5)
            if not 1 <= mm <= 65535:
                expected = 0
                outside += 1
            else:
                expected = mm
        x, y = oriented_xy(index % native_width, index // native_width,
                           native_width, native_height, orientation)
        assert png_values[y * png_width + x] == expected, f"Depth PNG mismatch at ({x}, {y})"
    assert manifest["depth"]["source_invalid_count"] == invalid
    assert manifest["depth"]["out_of_range_count"] == outside

    calibration = json.loads(read("depth_calibration.json"))
    assert calibration["capture_id"] == capture_id
    assert manifest["depth"]["calibration_section"] == "png_oriented"
    native_cal = calibration["native"]
    oriented_cal = calibration["png_oriented"]
    assert native_cal["applies_to"] == ["depth_hdis.bin", "depth_hdep.bin"]
    assert oriented_cal["applies_to"] == "depth.png"
    for calibration in (native_cal, oriented_cal):
        check_calibration(calibration)
    check_gravity(manifest)
    print(f"RGB: {manifest['rgb']['width']}x{manifest['rgb']['height']}; depth PNG: {png_width}x{png_height}")
    print(f"Verified capture {capture_id}")


def verify_versioned(read, names, folder_name, manifest):
    oriented_rgb = manifest["schema_version"] == 3
    assert manifest["capture_folder"] == folder_name
    assert isinstance(manifest["capture_id"], str) and manifest["capture_id"]
    assert manifest["device"]["model"] and manifest["device"]["ios_version"]
    primary = manifest["primary_capture"]
    depth = primary["depth"]
    rgb = primary["rgb"]
    followup = manifest.get("followup_capture")
    expected_files = FILES | ({"rgb_48mp.jpg"} if followup else set())
    assert set(names) == expected_files
    assert primary["camera_device_type"] == "AVCaptureDeviceTypeBuiltInLiDARDepthCamera"
    assert primary["requested_at_utc"]
    assert rgb["file"] == "rgb.jpg" and rgb["coordinate_system"] == (
        "exif_oriented_raster" if oriented_rgb else "encoded_jpeg_raster")
    assert rgb["lens_correction"] == "system_processed"
    assert rgb["calibration_file"] == depth["calibration_file"] == "depth_calibration.json"
    assert rgb["calibration_section"] == ("exif_oriented" if oriented_rgb else "unrotated")
    orientation = rgb["source_exif_orientation"] if oriented_rgb else rgb["exif_orientation"]
    assert orientation in range(1, 9)
    if oriented_rgb:
        assert rgb["exif_orientation"] == 1
        assert rgb["applied_exif_orientation"] == orientation
        assert (rgb["height"] > rgb["width"]) == (orientation >= 5)
    else:
        assert rgb["applied_exif_orientation"] in PROCESSED_APPLIED_ORIENTATIONS
        assert rgb["width"] > rgb["height"], "rgb.jpg raster is not sensor-native"
    assert jpeg_info(read("rgb.jpg")) == (
        (rgb["width"], rgb["height"]), rgb["exif_orientation"])
    if "lens_position_at_request" in primary:
        check_lens_position(primary["lens_position_at_request"])
    if oriented_rgb:
        check_orientation_lock(primary, orientation)
    else:
        assert "orientation_lock" not in primary
    assert depth["requested_format"] in ("hdep", "unknown")
    assert depth["active_format_at_capture"] in ("hdep", "unknown")
    assert depth["delivered_format"] == "hdis"
    assert depth["accuracy"] in ("absolute", "relative")
    assert isinstance(depth["filtered"], bool)

    samples = {}
    for key, fourcc, unit in (("disparity", "hdis", "inverse_meters"),
                              ("metric_depth", "hdep", "meters")):
        info = depth[key]
        fmt = info["format"]
        assert info["file"] == f"depth_{fourcc}.bin"
        assert info["coordinate_system"] == "native_depth_map_unrotated"
        assert info["calibration_section"] == "unrotated"
        assert fmt == {"fourcc": fourcc, "unit": unit, "sample_type": "float16",
                       "byte_order": "little_endian", "row_layout": "packed_no_padding"}
        width, height = info["width"], info["height"]
        assert isinstance(width, int) and isinstance(height, int) and width > 0 and height > 0
        data = read(info["file"])
        assert len(data) == width * height * 2
        samples[fourcc] = [value for (value,) in struct.iter_unpack("<e", data)]
        assert any(math.isfinite(value) and value > 0 for value in samples[fourcc])
    assert (depth["disparity"]["width"], depth["disparity"]["height"]) == (
        depth["metric_depth"]["width"], depth["metric_depth"]["height"])
    assert depth["metric_depth"]["derived_from"] == "disparity"

    png = depth["png"]
    assert png["file"] == "depth.png" and png["derived_from"] == "metric_depth"
    assert png["coordinate_system"] == "depth_map_after_exif_orientation"
    assert png["calibration_section"] == "exif_oriented"
    assert png["applied_exif_orientation"] == orientation
    assert png["format"] == {"encoding": "png_gray16", "unit": "mm", "invalid_value": 0}
    png_width, png_height, png_values = png_pixels(read("depth.png"))
    native_width, native_height = depth["metric_depth"]["width"], depth["metric_depth"]["height"]
    expected_size = ((native_height, native_width) if orientation >= 5 else
                     (native_width, native_height))
    assert (png_width, png_height) == expected_size == (png["width"], png["height"])
    assert any(png_values)
    invalid = outside = 0
    for index, value in enumerate(samples["hdep"]):
        if not math.isfinite(value) or value <= 0:
            expected = 0
            invalid += 1
        else:
            mm = math.floor(value * 1000 + 0.5)
            if not 1 <= mm <= 65535:
                expected = 0
                outside += 1
            else:
                expected = mm
        x, y = oriented_xy(index % native_width, index // native_width,
                           native_width, native_height, orientation)
        assert png_values[y * png_width + x] == expected
    assert png["zero_pixel_counts"] == {"invalid_metric_depth": invalid, "out_of_mm_range": outside}
    assert png_values.count(0) == invalid + outside

    calibration = json.loads(read("depth_calibration.json"))
    assert calibration["schema_version"] == manifest["schema_version"]
    assert calibration["capture_id"] == manifest["capture_id"]
    assert calibration["source"] == "AVDepthData.cameraCalibrationData"
    unrotated, oriented = calibration["unrotated"], calibration["exif_oriented"]
    assert unrotated["applies_to"] == ["depth_hdis.bin", "depth_hdep.bin"]
    if oriented_rgb:
        assert "reference_image" not in unrotated
        assert unrotated["coordinate_system"] == "sensor_native_raster_unrotated"
        assert oriented["applies_to"] == ["rgb.jpg", "depth.png"]
        assert oriented["reference_image"] == "rgb.jpg"
    else:
        assert unrotated["reference_image"] == "rgb.jpg"
        assert unrotated["coordinate_system"] == "encoded_jpeg_raster_unrotated"
        assert oriented["applies_to"] == "depth.png"
    assert oriented["coordinate_system"] == "exif_oriented_raster"
    assert oriented["derived_by"] == "AVDepthData.applyingExifOrientation"
    for item in (unrotated, oriented):
        check_calibration(item)
    assert (oriented if oriented_rgb else unrotated)["intrinsic_matrix_reference_dimensions"] == {
        "width": rgb["width"], "height": rgb["height"]}
    if oriented_rgb:
        assert rgb["width"] * png["height"] == rgb["height"] * png["width"]
        native_dims = unrotated["intrinsic_matrix_reference_dimensions"]
        assert native_dims["width"] * native_height == native_dims["height"] * native_width
    check_oriented_calibration(unrotated, oriented, orientation)
    check_gravity({"gravity": primary["gravity"]})

    validation = manifest["validation_status"]
    assert validation["intrinsics_on_rgb_jpeg"] == "unverified"
    assert validation["rgb_depth_pixel_alignment"] == "unverified"
    assert validation["gravity_camera_frame_alignment"] in GRAVITY_ALIGNMENT_STATUSES
    if followup:
        assert followup["camera_device_type"] == "AVCaptureDeviceTypeBuiltInWideAngleCamera"
        assert followup["calibration"] == "not_captured"
        assert followup["requested_at_utc"] > primary["requested_at_utc"]
        high = followup["rgb"]
        assert high["file"] == "rgb_48mp.jpg" and high["coordinate_system"] == "encoded_jpeg_raster"
        assert high["width"] * high["height"] >= 45_000_000
        assert high["source_method"] in ("processed_jpeg", "proraw_derived_jpeg")
        assert high["lens_correction"] == ("disabled" if high["source_method"] == "proraw_derived_jpeg"
                                            else "system_processed")
        rotated_processed = oriented_rgb and "orientation_lock" in followup
        if high["source_method"] == "processed_jpeg" and rotated_processed:
            # v3 with orientation lock: the Exif orientation is baked into the pixels like rgb.jpg.
            assert high["exif_orientation"] == 1
            assert high["applied_exif_orientation"] in range(1, 9)
            assert (high["height"] > high["width"]) == (high["applied_exif_orientation"] >= 5)
        elif high["source_method"] == "processed_jpeg":
            assert high["applied_exif_orientation"] in PROCESSED_APPLIED_ORIENTATIONS
            assert high["exif_orientation"] in range(1, 9)
            assert high["width"] > high["height"], "rgb_48mp.jpg raster is not sensor-native"
        else:
            assert high["applied_exif_orientation"] in range(1, 9)
            assert (high["height"] > high["width"]) == (high["applied_exif_orientation"] >= 5)
            assert high["exif_orientation"] is None or high["exif_orientation"] in range(1, 9)
        assert jpeg_info(read("rgb_48mp.jpg"),
                         allow_missing_orientation=high["source_method"] == "proraw_derived_jpeg") == (
            (high["width"], high["height"]), high["exif_orientation"] or 1)
        for key, checker in (("zoom_factor_at_request", lambda x: math.isfinite(x) and x >= 1),
                             ("lens_position_at_request", lambda x: math.isfinite(x) and 0 <= x <= 1)):
            if key in followup:
                assert checker(followup[key])
        if "seconds_after_primary_capture" in followup:
            assert math.isclose(followup["seconds_after_primary_capture"],
                                followup["captured_host_time_seconds"] - primary["captured_host_time_seconds"],
                                abs_tol=0.001)
            assert followup["seconds_after_primary_capture"] > 0
        if rotated_processed or high["source_method"] == "proraw_derived_jpeg":
            source = high["applied_exif_orientation"]
        else:
            source = high["exif_orientation"]
        if oriented_rgb:
            check_orientation_lock(followup, source)
        else:
            assert "orientation_lock" not in followup
        check_gravity({"gravity": followup["gravity"]})
        assert validation["followup_rgb_depth_alignment"] == "unverified_separate_capture"
    else:
        assert "followup_rgb_depth_alignment" not in validation
    print(f"rgb.jpg: {rgb['width']}x{rgb['height']}, saved Exif {rgb['exif_orientation']}, "
          f"source Exif {orientation}, "
          f"landscape raster: {rgb['width'] > rgb['height']}; "
          f"camera_frame: {primary['gravity'].get('camera_frame', 'unavailable')}")
    if followup:
        high = followup["rgb"]
        print(f"rgb_48mp.jpg: {high['width']}x{high['height']}, "
              f"Exif {high['exif_orientation']}, landscape raster: {high['width'] > high['height']}; "
              f"camera_frame: {followup['gravity'].get('camera_frame', 'unavailable')}")
    print(f"Verified v2 capture {manifest['capture_id']}")


def verify_calibration(read, names, folder_name):
    images = sorted(name for name in names if name.startswith("rgb_") and name.endswith(".jpg"))
    assert images, "No calibration images"
    if folder_name.startswith("calibration_"):
        match = re.fullmatch(
            r"calibration_(12|48)mp_\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}(?:_(?:[2-9]|[1-9]\d+))?",
            folder_name,
        )
        assert match, "Invalid calibration folder name"
        resolution = int(match.group(1))
        expected_images = [f"rgb_{resolution}mp_{index:04d}.jpg" for index in range(1, len(images) + 1)]
        assert images == expected_images, "Calibration image resolution or sequence does not match folder"
    assert set(names) == {
        name for image in images for name in (image, image[:-4] + ".json")
    }, "Unexpected or missing calibration files"
    methods = set()
    corrections = set()
    sizes = set()
    resolutions = set()
    apple_sets = set()
    for image in images:
        metadata = json.loads(read(image[:-4] + ".json"))
        assert metadata["file"] == image
        if image.startswith("rgb_48mp_"):
            resolutions.add(48)
            assert metadata["camera_device_type"] == "AVCaptureDeviceTypeBuiltInWideAngleCamera"
            check_high_resolution(metadata, read(image))
        else:
            assert image.startswith("rgb_12mp_")
            resolutions.add(12)
            assert metadata["camera_device_type"] == "AVCaptureDeviceTypeBuiltInLiDARDepthCamera"
            assert metadata["source_method"] == "processed_jpeg"
            # Older 12MP calibration sets recorded "disabled" for processed JPEG.
            assert metadata["lens_correction"] in ("system_processed", "disabled")
            assert metadata["width"] * metadata["height"] == 4032 * 3024
            assert jpeg_info(read(image)) == (
                (metadata["width"], metadata["height"]), metadata["exif_orientation"])
            # Older 12MP calibration sets have no applied_exif_orientation.
            if "applied_exif_orientation" in metadata:
                assert metadata["applied_exif_orientation"] == 1
                assert metadata["width"] > metadata["height"], "Processed 12MP JPEG is not a landscape raster"
            # Older 12MP calibration sets have neither field; newer sets must have both.
            apple = metadata.get("apple_calibration")
            apple_sets.add(apple is not None)
            if apple is not None:
                assert apple["applies_to"] == image
                assert apple["source"] == "AVDepthData.cameraCalibrationData"
                assert apple["coordinate_system"] == "encoded_jpeg_raster_unrotated"
                check_calibration(apple)
                dimensions = apple["intrinsic_matrix_reference_dimensions"]
                assert (dimensions["width"], dimensions["height"]) == (metadata["width"], metadata["height"])
                check_lens_position(metadata["lens_position_at_request"])
        methods.add(metadata["source_method"])
        corrections.add(metadata["lens_correction"])
        sizes.add(tuple(sorted((metadata["width"], metadata["height"]))))
    assert len(methods) == len(corrections) == len(sizes) == len(resolutions) == 1, "Mixed calibration capture settings"
    assert len(apple_sets) <= 1, "Apple calibration data is recorded for only some images"
    print(f"Verified {len(images)} calibration images in {folder_name}")


def main():
    if not __debug__:
        raise RuntimeError("Run without Python -O; verification uses assertions")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("capture", type=Path, help="Capture folder or exported ZIP")
    path = parser.parse_args().capture
    if path.is_dir():
        # Finder may add this to a copied folder; it is not part of the capture.
        names = [item.name for item in path.iterdir() if item.name != ".DS_Store"]
        if (path / "capture.json").exists():
            verify(lambda name: (path / name).read_bytes(),
                   [name for name in names if (path / name).is_file()], path.name)
        else:
            verify_calibration(lambda name: (path / name).read_bytes(),
                               names, path.name)
    else:
        with zipfile.ZipFile(path) as archive:
            assert archive.testzip() is None, "ZIP checksum mismatch"
            entries = archive.namelist()
            assert len(entries) == len(set(entries)), "Duplicate ZIP entries"
            assert all(not entry.endswith("/") and "\\" not in entry for entry in entries)
            folders = {entry.split("/", 1)[0] for entry in entries}
            assert len(folders) == 1, "ZIP contains multiple capture folders"
            folder_name = folders.pop()
            assert all(entry.startswith(folder_name + "/") for entry in entries)
            names = [entry[len(folder_name) + 1:] for entry in entries]
            read = lambda name: archive.read(folder_name + "/" + name)
            if "capture.json" in names:
                verify(read, names, folder_name)
            else:
                verify_calibration(read, names, folder_name)


if __name__ == "__main__":
    main()
