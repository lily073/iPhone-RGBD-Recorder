# RGBD・較正撮影データの保存形式

## ファイル構成

1回の通常撮影で `Documents/Captures/capture_<撮影日時>/` に次の6ファイルを保存し、同名の転送用ZIPを `Documents/Exports/` に作る。日時は端末の現地時刻による `yyyy-MM-dd_HH-mm-ss` で、同じ秒に重複すると `_2` などを付ける。

48MP追加撮影オプションを選んで成功した場合は7ファイル目の`rgb_48mp.jpg`を同じフォルダ・ZIPに追加する。まず6ファイルをフォルダに保存し、48MP写真の後にZIPを作る。追加撮影に失敗した場合は6ファイルのZIPを作る。撮影中は`Captures/.pending-followup-capture_...`を印として残し、ZIP作成成功後に取り除く。途中終了時は次回起動時に未確定の撮影フォルダとZIPを削除する。ZIP作成に失敗した場合は「ZIPを再作成」で再試行できる。通常の12MP撮影フォルダは再起動後も残るが、48MP追加撮影分はZIP完成前にアプリを終了すると次回起動時に破棄される。

ZIPは元ファイルを1 MBずつ読み、同じ保存先の`.pending-zip-...`へ順次書き込む。全件を書き終えてファイルを閉じた後、正式な`.zip`へ切り替える。途中でアプリが終了した場合に残る未完成の一時ZIPは、次回起動時に削除する。再作成時は新しいZIPが完成するまで既存のZIPを残す。非圧縮ZIPのため、ZIPの容量は元ファイルの合計に近い。旧ZIPを置き換える場合は一時的に両方の容量が必要になる。

| ファイル | 内容 | 座標系 |
| --- | --- | --- |
| `rgb.jpg` | 写真出力の元JPEGバイト列（4032×3024） | 未回転の符号化ラスター＋Exif向き |
| `depth_hdis.bin` | 受信したFloat16視差（1/m） | 未回転（`native`） |
| `depth_hdep.bin` | AVFoundationで変換したFloat16距離（m） | 未回転（`native`） |
| `depth.png` | 16-bitグレースケールの距離（mm、`0`は無効） | Exif向きに回転済み（`png_oriented`） |
| `depth_calibration.json` | カメラ較正（K、歪みLUT） | `native` と `png_oriented` の2節 |
| `capture.json` | 撮影条件、寸法、形式、重力方向 | — |
| `rgb_48mp.jpg`（オプション） | 後追いの広角カメラJPEG（実画素数45MP以上）。Apple ProRAW対応端末ではProRAWを優先してCore ImageでRGB JPEGに変換し、非対応端末では通常JPEGを試す | JPEG方式は未回転ラスター＋Exif向き。ProRAW変換方式は回転済みラスター（向き1） |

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
| `capture_id`、`capture_folder`、`captured_at_utc` | 撮影ID（UUID）、フォルダ名、12MP撮影の要求時刻 |
| `captured_host_time_seconds`（取得できた場合） | 12MP写真の撮影時刻を端末の単調増加ホスト時計で表した値。UTCではない |
| `device_model`、`ios_version`、`camera_device_type` | 端末情報 |
| `rgb` | `file`、`width`、`height`（Exif回転前の画素配列）、`exif_orientation`、`coordinate_system`、`lens_correction`（`system_processed`） |
| `depth_hdis`、`depth_hdep` | `file`、寸法、`fourcc`、`unit`、`sample_type`、`byte_order`、`row_layout`、`coordinate_system`、`calibration_file`、`calibration_section`（`native`）。`depth_hdep.converted_from` は `depth_hdis.bin` |
| `depth` | PNGの情報と撮影時の形式。`selected_fourcc`（要求した形式）、`active_fourcc_at_capture`（撮影時の設定）、`source_fourcc`（実際に届いた形式）、`converted_fourcc`、`unit`、`invalid_value`、`source_invalid_count`、`out_of_range_count`、`accuracy`、`filtered`、`applied_exif_orientation`、`calibration_section`（`png_oriented`） |
| `depth_calibration_file`、`rgb_depth_alignment` | 較正ファイル名、位置合わせ精度の検証状態 |
| `gravity` | シャッター時の重力方向（下記） |
| `rgb_48mp`（オプション） | `file`、実寸法、Exif向き、撮影要求時刻、広角カメラ種別、`source_method`（`processed_jpeg`または`proraw_derived_jpeg`）、`lens_correction`、追加写真に最も近い重力サンプル、取得できた場合の`captured_host_time_seconds`と`seconds_after_rgb_capture`、要求時の`zoom_factor_at_request`・`lens_position_at_request`、`depth_alignment: "unverified_separate_capture"`。Depth較正はこの写真には適用しない |

48MP画像は12MP＋Depthセットの保存後に別撮影する。`requested_at_utc`は各写真の**要求時刻**である。`captured_host_time_seconds`は写真のタイムスタンプから求めたホスト時計の値で、UTCとして解釈しない。両写真の差を`seconds_after_rgb_capture`に記録する。追加写真の`gravity.camera_frame`は広角カメラの未回転座標系であり、向きを適用済みの`rgb_48mp.jpg`の画素座標系ではない。端末や被写体の動きにより、12MP画像・Depthと視点や構図が変わり得る。48MP用K・歪みLUTは取得していない。

### `lens_correction`の定義

| 値 | 対象 | 意味 |
| --- | --- | --- |
| `system_processed` | 通常の12MP RGB、12MP較正、処理済みJPEGによる48MP撮影 | カメラと写真出力の歪み補正設定はオフにするが、システムのJPEG処理後の幾何が完全に未補正とは証明していない |
| `disabled` | ProRAWから現像した48MP JPEG | `CIRAWFilter.isLensCorrectionEnabled = false`を明示して現像した |

旧版の12MP較正JSONには、処理済みJPEGにも`disabled`と記録したものがある。検証器は旧データとの互換性のため受け入れるが、新規撮影では`system_processed`を記録する。

## 較正用撮影

`Documents/Calibration/calibration_12mp_<開始日時>/` または `calibration_48mp_<開始日時>/` に、それぞれ`rgb_12mp_0001.jpg`または`rgb_48mp_0001.jpg`と対応するJSONを連番で保存する。同じ秒に重複するとフォルダ名に`_2`などを付ける。撮影中は `Calibration/.pending-calibration_...` という印があり、通常撮影へ戻るときに同名のZIPを`Documents/CalibrationExports/`へ1回作成し、成功後に印を取り除いて確定する。ZIPの中は同名の較正フォルダ1つとJPEG・JSONの組だけで、Depthファイルは含まない。ZIP作成前にアプリが終了した場合、未確定フォルダとZIPは次回起動時に削除する。ZIP作成に失敗した場合は起動中に画像とJSONを残し、画面の「較正用ZIPを再作成」で再試行できる。新形式のフォルダ名は検証器で解像度表記と連番を確認する。旧版の日時のみのフォルダ名は変更せず、検証器でも受け入れる。旧形式の較正フォルダも画像名と対応するJSONが現行のZIP作成処理で確認できれば再作成候補にする。通常撮影も形式が確認できるフォルダだけを候補にする。

12MPは通常撮影と同じLiDARカメラ・JPEG/Depth配信設定を使うが、Depthファイルは保存しない。48MPは通常の追加写真と同じ広角カメラ・ProRAW優先・現像処理を使う。JSONには画像寸法、Exif向き、要求時刻、撮影時のホスト時計値（取得できた場合）、撮影方式、レンズ補正設定を記録する。48MPでは要求時のズーム倍率とレンズ位置も記録する。レンズ位置は固定値ではなく記録値である。較正値の推定と精度検証はアプリ外で行う。

### `gravity`

IMU（CoreMotionの `CMDeviceMotion.gravity`）を100 Hzで記録し、写真の撮影時刻に最も近いサンプルを保存する。単位はg（大きさ約1の方向ベクトル）。補助情報のため、取得できなくても撮影は失敗にしない。

| キー | 内容 |
| --- | --- |
| `available` | 取得できたか。`false` の場合は `reason` に理由を記録する |
| `device_frame` | 端末座標系：+xが右端、+yが上端、+zが画面から手前（縦持ちで画面を見た向き） |
| `camera_frame` | 未回転ラスターのカメラ座標系：+xが右（列方向）、+yが下（行方向）、+zが光軸の前方。`native` のKと同じ座標系 |
| `sample_offset_seconds` | 採用したサンプルの時刻から写真の時刻を引いた差（±0.1秒以内のみ採用） |

`camera_frame = (-device.y, -device.x, -device.z)`。この対応は、縦持ちのJPEGがExif向き6になることから導いている。光軸と真上のなす角は `acos(-camera_frame.z)` で求められ、床版下面を真下から見上げると約0°になる。目安として、縦持ちで壁に向けると `camera_frame ≈ (1, 0, 0)`、天井へ真上に向けると `≈ (0, 0, -1)` になる。重力記録を追加する前の撮影には `gravity` がない。
