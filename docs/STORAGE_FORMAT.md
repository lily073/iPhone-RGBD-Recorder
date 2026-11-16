# RGBD静止画の保存形式

## ファイル構成

1回の撮影で `Documents/Captures/<撮影日時>/` に次の6ファイルを保存し、同名の転送用ZIPを `Documents/Exports/` に作る。フォルダ名は端末の現地時刻による `yyyy-MM-dd_HH-mm-ss` で、同じ秒に重複すると `_2` などを付ける。

48MP追加撮影オプションを選んで成功した場合は7ファイル目の`rgb_48mp.jpg`を同じフォルダ・ZIPに追加する。まず従来の6ファイルとZIPを保存してから追加撮影するため、追加撮影の失敗は既存セットを失わせない。

| ファイル | 内容 | 座標系 |
| --- | --- | --- |
| `rgb.jpg` | 写真出力の元JPEGバイト列（4032×3024） | 未回転の符号化ラスター＋Exif向き |
| `depth_hdis.bin` | 受信したFloat16視差（1/m） | 未回転（`native`） |
| `depth_hdep.bin` | AVFoundationで変換したFloat16距離（m） | 未回転（`native`） |
| `depth.png` | 16-bitグレースケールの距離（mm、`0`は無効） | Exif向きに回転済み（`png_oriented`） |
| `depth_calibration.json` | カメラ較正（K、歪みLUT） | `native` と `png_oriented` の2節 |
| `capture.json` | 撮影条件、寸法、形式、重力方向 | — |
| `rgb_48mp.jpg`（オプション） | 後追いの広角カメラJPEG（実画素数45MP以上）。通常のJPEGが12MPに下がる場合はApple ProRAWをCore ImageでRGB JPEGに変換 | JPEG方式は未回転ラスター＋Exif向き。ProRAW変換方式は回転済みラスター（向き1） |

`.bin` は各行の余白を除いた行優先・リトルエンディアンのFloat16配列で、バイト数は `width * height * 2`。カメラには `hdep` を要求するが、実機の静止画コールバックには `hdis` が届く。受信値をそのまま `depth_hdis.bin` に保存し、`AVDepthData.converting(toDepthDataType:)` で得たメートル値を `depth_hdep.bin` に保存する。`hdis` 以外が届いた場合や変換できない場合は保存失敗とする。`depth.png` は `hdep` をExif回転して整数mmに丸めたもので、元の値を可逆には保持しない。

## 較正（`depth_calibration.json`）

値は `AVDepthData.cameraCalibrationData` から撮影ごとに取得する。AppleはこれをDepthマップが位置合わせされたカメラの較正と定義しており、Kは**Depthが位置合わせされたRGB広角カメラのK**と解釈できる。LiDAR測距素子そのもののKではない。LiDARカメラは構成カメラが1台のため、`AVCapturePhoto.cameraCalibrationData` は取得できない。RGBのKを得る経路はこれだけである。

- トップレベル：`capture_id`、`source`
- `native` 節（`depth_*.bin` と未回転JPEGラスター用）と `png_oriented` 節（`depth.png` 用）
  - `applies_to`
  - `intrinsic_matrix_column_major`：`[fx,0,0, 0,fy,0, cx,cy,1]`。数学表記では `[[fx,0,cx],[0,fy,cy],[0,0,1]]`
  - `intrinsic_matrix_reference_dimensions`：Kの画素単位の基準寸法（4032×3024）
  - `lens_distortion_center`、`lens_distortion_lookup_table`、`inverse_lens_distortion_lookup_table`

利用時の注意：

- **Kは撮影ごとに変わる**（実測のfxは約2867〜2889）。固定値にせず、その撮影の値を使う。
- Depth画素で使う場合はKを `depth幅 / 4032`（= `depth高さ / 3024`）倍する。
- 未回転の `rgb.jpg` と `.bin` には `native` を使う。MATLABの `imread` はExif向きを適用しないため、読み込んだ配列にはそのまま `native` が対応する。
- Depthマップはレンズ歪みを含むRGB画像に合わせて作られている。厳密な3D投影には歪みLUTの補正が必要である。
- JPEGとDepthの画素対応精度と、Kを保存JPEGへ適用したときの精度は実測で未検証（`capture.json` の `rgb_depth_alignment: "unverified"`）。

## メタデータ（`capture.json`）

| キー | 内容 |
| --- | --- |
| `capture_id`、`capture_folder`、`captured_at_utc` | 撮影ID（UUID）、フォルダ名、撮影時刻 |
| `device_model`、`ios_version`、`camera_device_type` | 端末情報 |
| `rgb` | `file`、`width`、`height`（Exif回転前の画素配列）、`exif_orientation`、`coordinate_system` |
| `depth_hdis`、`depth_hdep` | `file`、寸法、`fourcc`、`unit`、`sample_type`、`byte_order`、`row_layout`、`coordinate_system`、`calibration_file`、`calibration_section`（`native`）。`depth_hdep.converted_from` は `depth_hdis.bin` |
| `depth` | PNGの情報と撮影時の形式。`selected_fourcc`（要求した形式）、`active_fourcc_at_capture`（撮影時の設定）、`source_fourcc`（実際に届いた形式）、`converted_fourcc`、`unit`、`invalid_value`、`source_invalid_count`、`out_of_range_count`、`accuracy`、`filtered`、`applied_exif_orientation`、`calibration_section`（`png_oriented`） |
| `depth_calibration_file`、`rgb_depth_alignment` | 較正ファイル名、位置合わせ精度の検証状態 |
| `gravity` | シャッター時の重力方向（下記） |
| `rgb_48mp`（オプション） | `file`、実寸法、Exif向き、撮影要求時刻、広角カメラ種別、`source_method`（`processed_jpeg`または`proraw_derived_jpeg`）、`depth_alignment: "unverified_separate_capture"`。Depth較正はこの写真には適用しない |

48MP画像は12MP＋Depthセットの保存後に別撮影する。`rgb_48mp.requested_at_utc`は追加撮影の**要求時刻**であり、正確な露光時刻ではない。端末や被写体の動きにより、12MP画像・Depthと視点や構図が変わり得る。

### `gravity`

IMU（CoreMotionの `CMDeviceMotion.gravity`）を100 Hzで記録し、写真の撮影時刻に最も近いサンプルを保存する。単位はg（大きさ約1の方向ベクトル）。補助情報のため、取得できなくても撮影は失敗にしない。

| キー | 内容 |
| --- | --- |
| `available` | 取得できたか。`false` の場合は `reason` に理由を記録する |
| `device_frame` | 端末座標系：+xが右端、+yが上端、+zが画面から手前（縦持ちで画面を見た向き） |
| `camera_frame` | 未回転ラスターのカメラ座標系：+xが右（列方向）、+yが下（行方向）、+zが光軸の前方。`native` のKと同じ座標系 |
| `sample_offset_seconds` | 採用したサンプルの時刻から写真の時刻を引いた差（±0.1秒以内のみ採用） |

`camera_frame = (-device.y, -device.x, -device.z)`。この対応は、縦持ちのJPEGがExif向き6になることから導いている。光軸と真上のなす角は `acos(-camera_frame.z)` で求められ、床版下面を真下から見上げると約0°になる。目安として、縦持ちで壁に向けると `camera_frame ≈ (1, 0, 0)`、天井へ真上に向けると `≈ (0, 0, -1)` になる。重力記録を追加する前の撮影には `gravity` がない。
