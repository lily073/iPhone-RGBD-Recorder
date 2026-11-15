# RGBD静止画の保存形式と経緯

## 現行アプリの新規撮影

1回の撮影で、`Documents/Captures/<撮影日時>/`に`rgb.jpg`、`depth.png`、`depth_calibration.json`、`capture.json`を保存する。フォルダ名は端末の現地時刻による`yyyy-MM-dd_HH-mm-ss`で、同じ秒に重複すると`_2`などを付ける。同名の転送用ZIPを`Documents/Exports/`にも作る。JPEGは元のバイト列を保存し、Exifの表示向きを保持する。DepthマップとDepth側較正にはそのExif向きを適用してから保存する。JPEGとDepthの精密な画素対応は未検証である。

`depth.png`は16-bit・1チャンネルのグレースケールPNG。画素値はmm単位で、`0`は無効。メートル値は有効画素の値を1000で割って求める。`capture.json`の`depth.unit`にも`mm`を記録する。

現在の`capture.json`には、撮影全体の`capture_id`、`capture_folder`、`captured_at_utc`、`device_model`、`ios_version`、`camera_device_type`、`depth_calibration_file`、`rgb_depth_alignment`を保存する。`rgb`には`file`、`width`、`height`、`exif_orientation`、`coordinate_system`を保存する。`depth`には`file`、`width`、`height`、`source_fourcc`、`converted_fourcc`、`encoding`、`unit`、`invalid_value`、`source_invalid_count`、`out_of_range_count`、`accuracy`、`filtered`、`applied_exif_orientation`、`coordinate_system`を保存する。幅と高さは各ファイルの実寸で、RGBの寸法はExif表示回転前のJPEG画素配列を指す。

現在の`depth_calibration.json`には、`capture_id`、`applies_to`、`source`、`intrinsic_matrix_column_major`、`intrinsic_matrix_reference_dimensions`（`width`、`height`）、`lens_distortion_center`（`x`、`y`）、`lens_distortion_lookup_table`、`inverse_lens_distortion_lookup_table`を保存する。Kの参照寸法はDepth PNGの寸法とは異なり得る。Depth側のKをRGB写真のKとして扱わない。

両JSONに`schema_version`は保存しない。`capture.json`には`av_capture_request_id`、`av_resolved_request_id`、`photo_rotation_angle_degrees`、`depth.sample_type`、`depth.scale_to_meters`も保存しない。撮影要求IDの一致確認と写真の回転設定は撮影中に引き続き行う。旧形式のJSONは下の履歴に記す。

## 過去の保存形式（参照用）

以下は当時の仕様案と実機検証の経緯であり、現在の新規撮影のJSON項目を示すものではない。

### v3: 転送用の読みやすい名前

撮影のフォルダ名と転送用ZIP名を、端末の現地時刻による`yyyy-MM-dd_HH-mm-ss`に変更した。同じ秒に既存の名前がある場合は`_2`、`_3`を付ける。ZIP内には同名フォルダと4ファイルだけを入れ、`__MACOSX`などの付随ファイルを入れない。ZIPは`Documents/Exports/<capture_folder>.zip`、4ファイルは`Documents/Captures/<capture_folder>/`に置く。

当時の`capture_id`は完全なUUIDをJSON内に保持し、フォルダ名とは独立させた。`capture.json`と`depth_calibration.json`の`schema_version`は`3`だった。`capture.json`に`capture_folder`を追加し、実際のフォルダ名およびZIPのベース名と一致させた。既存のv1/v2セットは名前とJSONを変更しなかった。v3の読み出しでは`capture_id`を2つのJSON間で比較し、`capture_folder == folder.name`を確認する。v1/v2では`capture_id == folder.name`を確認する。RGB/Depthの向きと画素形式はv2と同じ。

### v2: 縦持ち・横持ちの向き対応

v1の実機撮影では、縦持ちと横持ちの両方でJPEGのExif向きが`6`になった。横持ちのJPEGはビューアーで横倒しになり、縦持ちでは未回転のDepth PNGが横向きに見えた。v2では撮影時に`AVCaptureDevice.RotationCoordinator`が返す角度を写真出力の`videoRotationAngle`へ設定する。JPEGは`fileDataRepresentation()`のバイトをそのまま保存する。保存JPEGからExif向きを再読し、その向きを`AVDepthData.applyingExifOrientation(_:)`へ渡してDepthマップとDepth側較正を一緒に変換してからPNG化する。

v2の`capture.json`と`depth_calibration.json`は`schema_version: 2`とする。`capture.json`には`photo_rotation_angle_degrees`、`depth.applied_exif_orientation`を追加し、`depth.coordinate_system`は`depth_map_after_exif_orientation`とする。`rgb_depth_alignment`は引き続き`unverified`。`depth.width`と`depth.height`は回転後の実寸を保存し、較正JSONは回転後の`AVDepthData.cameraCalibrationData`から作る。過去のv1セットは変更しない。

v2の縦持ち・横持ち撮影の輪郭比較は[重ね合わせの検証記録](ALIGNMENT_CHECK_2026-11-15.md)に残した。以下は元のv1保存仕様案であり、読み出し例の`schema_version == 1`もv1セットだけを対象とする。

### v1: 最初の保存仕様案

対象は、1回の `AVCapturePhotoOutput` 静止画要求から得た JPEG、LiDAR視差、Depth側較正である。実機で確認した同時撮影のJPEGは4032×3024、視差マップは768×576の `hdis`（Float16、1/m、`absolute`）。Depth保存を16-bitグレースケールPNGのメートル距離へ変更する案とした。当時はAVFoundationからの変換、PNGエンコード、座標対応を未検証としていた。現在のアプリでは変換とPNGの読み戻しを実装済みで、精密な座標対応は未検証である。

#### 1撮影のファイル構成

```text
Documents/Captures/
  <capture_id>/
    rgb.jpg
    depth.png
    depth_calibration.json
    capture.json
```

`capture_id` は撮影ボタンを押した時点で生成するUUID。4ファイルは同じ撮影要求から作り、`capture.json` を最後に原子的に書く。JPEG・有効なDepth・Depth較正のいずれかが欠けた場合は成功セットとして公開せず、画面に失敗を表示する。途中書き込み用フォルダから完成フォルダへの移動は全ファイルが書けた後に行う。フォルダ名とJSON内の `capture_id` を一致させる。複数回のコールバックが起きたら、期待した写真1件以外を混ぜず失敗として記録する。

#### `rgb.jpg`

`AVCapturePhoto.fileDataRepresentation()` のJPEGをバイト変更なしで保存する。Exif orientationを保持する。JPEGの幅・高さは保存したファイルをImage I/Oで再読して得た**符号化ラスター**の寸法とし、表示時に回転した寸法と区別する。DepthをJPEGへ埋め込まない。RGB写真側のKは保存しない。Depth側のKをRGBのKとして解釈しない。

#### `depth.png`

Stray Scannerと同じく、**16-bit・1チャンネルのグレースケールPNG**に距離をミリメートル単位の符号なし整数で保存する。`1000` は1 m、`0` は無効画素。PNG圧縮は可逆だが、元のFloat16視差から整数ミリメートルへの変換は可逆ではない。JPEGは引き続き `rgb.jpg` に保存する。

入力はこのアプリで実測した `hdis` の `AVDepthData`。まず `availableDepthDataTypes` に `kCVPixelFormatType_DepthFloat32`（またはFloat16）があることを確認し、`converting(toDepthDataType:)` でメートル単位のDepthへ変換する。これはAVFoundation自身の変換であり、Stray ScannerのARKitフレームを流用しない。変換後の幅・高さ・単位・精度を確認する。API変換が利用できない場合は成功セットとして保存せず、別途変換方法を検討する。

各画素のメートル値 `z` が有限かつ正なら `round(z * 1000)` を計算し、1～65535に収まればその整数を保存する。非有限・0以下は `0`。正の値でも丸め後に範囲外となる画素は `0` とし、`capture.json` にその件数を別記する。最大表現距離は65.535 m、量子化刻みは1 mm。回転、補間、Depthフィルタリングは行わない。`absolute` は `AVDepthData.depthDataAccuracy` の記録値であり、各画素の誤差保証ではない。PNGを書いた後に再読し、16-bit単チャンネル・実寸法・画素値一致を確認する。

#### `capture.json`

UTF-8 JSON。v1の必須項目は次のとおり。寸法、型、単位、向き、取得状態は各撮影の実値を記録し、端末名から推定しない。

| 項目 | 内容 |
|---|---|
| `schema_version` | 整数 `1` |
| `capture_id` | フォルダ名と同じUUID文字列 |
| `captured_at_utc` | ISO 8601時刻（UTC、秒未満を含む） |
| `av_capture_request_id` | `AVCapturePhotoSettings.uniqueID`。診断・照合用 |
| `av_resolved_request_id` | `photo.resolvedSettings.uniqueID`。上記との一致を確認 |
| `device_model`, `ios_version` | 撮影環境 |
| `camera_device_type` | `builtInLiDARDepthCamera` |
| `rgb.file`, `rgb.width`, `rgb.height` | `rgb.jpg` と符号化ラスター寸法 |
| `rgb.exif_orientation` | 保存JPEGから読んだ1～8の値。実測値6を固定値にしない |
| `rgb.coordinate_system` | `encoded_jpeg_raster` |
| `depth.file`, `depth.width`, `depth.height` | `depth.png` とPNG実寸法 |
| `depth.source_fourcc`, `depth.converted_fourcc` | `hdis` とAVFoundation変換後のFourCC |
| `depth.encoding`, `depth.sample_type` | `png_gray16`, `uint16` |
| `depth.unit`, `depth.scale_to_meters` | `mm`, `0.001` |
| `depth.invalid_value` | `0` |
| `depth.source_invalid_count`, `depth.out_of_range_count` | 無効入力とPNGで表現不能な値の画素数 |
| `depth.accuracy` | `absolute` またはAPI実値 |
| `depth.filtered` | `false` またはAPI実値 |
| `depth.coordinate_system` | `native_depth_map_unrotated` |
| `depth_calibration_file` | `depth_calibration.json` |
| `rgb_depth_alignment` | v1では `unverified`。座標検証後に別バージョンで定義 |

`rgb_depth_alignment = unverified` は同時撮影であることを否定しない。JPEG画素とDepth画素を単純な縦横倍率で対応付けられるという主張を避けるための値である。`av_capture_request_id` はUUIDの代わりに使わない。

#### `depth_calibration.json`

UTF-8 JSON。値は `photo.depthData.cameraCalibrationData` から撮影ごとに取得する。較正がない撮影は成功セットにしない。v1の必須項目は次のとおり。

| 項目 | 内容 |
|---|---|
| `schema_version`, `capture_id` | `1`、同じUUID |
| `applies_to` | `depth.png` |
| `source` | `AVDepthData.cameraCalibrationData` |
| `intrinsic_matrix_column_major` | 9個のJSON数値。Swift `simd_float3x3` の列順で全要素を保存 |
| `intrinsic_matrix_reference_dimensions.width`, `.height` | Appleの参照寸法。実測値は4032×3024 |
| `lens_distortion_center.x`, `.y` | Appleの参照座標における中心 |
| `lens_distortion_lookup_table` | Float32値を順にJSON数値へ変換した配列。実測では42個 |
| `inverse_lens_distortion_lookup_table` | 同上。実測では42個 |

配列の長さは42に固定せず実値を保存する。LUTのバイト列はFloat32要素数を検証してから数値化する。Kの列優先配列 `[fx,0,0, 0,fy,0, cx,cy,1]` は数学表記では `[[fx,0,cx],[0,fy,cy],[0,0,1]]`。参照寸法4032×3024はKの座標単位であり、RGB側の較正という意味ではない。Depth画素へKを換算して3D点を作る場合も、Appleの歪みLUTによる補正と座標系の検証を先に行う。

#### 読み出し（v1のみ）

```python
import json
from pathlib import Path
import numpy as np
import cv2

folder = Path("Captures/<capture_id>")
meta = json.loads((folder / "capture.json").read_text())
cal = json.loads((folder / meta["depth_calibration_file"]).read_text())
assert meta["schema_version"] == cal["schema_version"] == 1
assert meta["capture_id"] == cal["capture_id"] == folder.name
assert meta["av_capture_request_id"] == meta["av_resolved_request_id"]
assert meta["depth"]["encoding"] == "png_gray16"
assert meta["depth"]["scale_to_meters"] == 0.001
w, h = meta["depth"]["width"], meta["depth"]["height"]
depth_mm = cv2.imread(str(folder / meta["depth"]["file"]), cv2.IMREAD_UNCHANGED)
assert depth_mm is not None and depth_mm.shape == (h, w)
assert depth_mm.dtype == np.uint16
valid = depth_mm != 0
depth_m = np.full((h, w), np.nan, dtype=np.float32)
depth_m[valid] = depth_mm[valid].astype(np.float32) * 0.001
```

JPEGはExif orientationを解釈できるデコーダーで表示する。v1のDepth配列にはJPEGのExif回転を暗黙に適用しない。表示画像上へ重ねる処理は、別途検証した回転・反転・画角・歪みの写像を使う。Exif orientation 6なら表示のためJPEGを時計回り90°回転するが、これはDepthとJPEGの画素対応の証明にはならない。後のv2以降では `AVDepthData.applyingExifOrientation(_:)` でマップと較正を一緒に変換している。

#### 当時の実装後の確認順

1. 最小レコーダーに上記4ファイル、セット単位の成功判定、FilesでのDocuments公開だけを残す。
2. 非対称な被写体でJPEG符号化ラスター・Exif表示・Depthの上下左右を比較し、回転と実際の画素対応を検証する。位置合わせを確認するまでは `rgb_depth_alignment` を変更しない。
3. 実機で繰り返し撮影し、4ファイルの存在、ID一致、JPEG4032×3024、Depth768×576、PNGの16-bit単チャンネル性、有効画素率、範囲外画素数、較正の存在を各セットで確認する。寸法や有効率の変化は記録し、固定条件で弾かない。
4. Filesから複数セットを取り出し、上記の読み出しを手順書にまとめる。

## 参照

- [実機結果](DEVICE_FINDINGS_2026-11-14.md)
- [Apple: AVDepthData](https://developer.apple.com/documentation/avfoundation/avdepthdata)
- [Apple: AVDepthData.converting(toDepthDataType:)](https://developer.apple.com/documentation/avfoundation/avdepthdata/converting(todepthdatatype:))
- [Stray Scanner: 保存形式](https://github.com/strayrobots/scanner/blob/main/docs/format.md)
- [Apple: AVCameraCalibrationData](https://developer.apple.com/documentation/avfoundation/avcameracalibrationdata)
- [Apple: AVDepthData.applyingExifOrientation](https://developer.apple.com/documentation/avfoundation/avdepthdata/applyingexiforientation(_:))
- [Apple: CVPixelBufferの行ストライド](https://developer.apple.com/library/archive/qa/qa1829/_index.html)
