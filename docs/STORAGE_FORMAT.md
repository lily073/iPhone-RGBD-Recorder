# RGBD・較正撮影データの保存形式

## 保存先と名前

アプリの`Documents`（Filesの「このiPhone内 › RGBDRecorder」）に次の4つの保存先を作る。

| 保存先 | 内容 |
| --- | --- |
| `Captures/capture_<撮影日時>/` | 通常撮影1回分のファイル（6ファイル、48MP追加時は7ファイル） |
| `Exports/capture_<撮影日時>.zip` | 上記フォルダの転送用ZIP |
| `Calibration/calibration_12mp_<開始日時>/`、`calibration_48mp_<開始日時>/` | 較正撮影1セッション分のJPEGとJSON |
| `CalibrationExports/<較正フォルダ名>.zip` | 上記フォルダの転送用ZIP |

日時は端末の現地時刻による `yyyy-MM-dd_HH-mm-ss`。同じ秒に重複すると `_2` などを付ける。ZIPには同名のフォルダが1つだけ入り、`__MACOSX` や `._` ファイルは含まない。非圧縮ZIPのため、容量は元ファイルの合計に近い。

## 通常撮影

### ファイル構成

| ファイル | 内容 | 座標系 |
| --- | --- | --- |
| `rgb.jpg` | 写真出力のJPEGをExif向きに従って回転した12MP JPEG | `depth.png`と同じ向きの実画素。Exif Orientationは1 |
| `depth_hdis.bin` | 受信したFloat16視差（1/m） | 未回転（`unrotated`） |
| `depth_hdep.bin` | AVFoundationで変換したFloat16距離（m） | 未回転（`unrotated`） |
| `depth.png` | 16-bitグレースケールの距離（mm、`0`は無効） | Exif向きに回転済み（`exif_oriented`） |
| `depth_calibration.json` | カメラ較正（K、歪みLUT） | `unrotated` と `exif_oriented` の2節 |
| `capture.json` | 撮影条件、寸法、形式、重力方向 | — |
| `rgb_48mp.jpg`（オプション） | 後追いの広角カメラJPEG（実画素数45MP以上）。Apple ProRAW対応端末ではProRAWを優先してCore ImageでRGB JPEGに変換し、非対応端末では通常JPEGを試す | 回転済みラスター（Exif Orientationは1）。JPEG方式は`rgb.jpg`と同じくExif向きを画素へ焼き込み、ProRAW変換方式は現像時に回転する。向きロック導入前のv3・v2のJPEG方式は未回転ラスター＋Exif向き |

`.bin` は各行の余白を除いた行優先・リトルエンディアンのFloat16配列で、バイト数は `width * height * 2`。カメラには `hdep` を要求するが、実機の静止画コールバックには `hdis` が届く。受信値をそのまま `depth_hdis.bin` に保存し、`AVDepthData.converting(toDepthDataType:)` で得たメートル値を `depth_hdep.bin` に保存する。`hdis` 以外が届いた場合や変換できない場合は保存失敗とする。`depth.png` は `hdep` をExif回転して整数mmに丸めたもので、元の値を可逆には保持しない。

### 較正（`depth_calibration.json`）

値は `AVDepthData.cameraCalibrationData` から撮影ごとに取得する。AppleはこれをDepthマップが位置合わせされたカメラの較正と定義しており、Kは**Depthが位置合わせされたRGB広角カメラのK**と解釈できる。LiDAR測距素子そのもののKではない。LiDARカメラは構成カメラが1台のため、`AVCapturePhoto.cameraCalibrationData` は取得できない。RGBのKを得る経路はこれだけである。新しい撮影には `schema_version: 3` を記録する。v2の撮影は未回転JPEGを保存し、v1にはこのキーがなく、`native` / `png_oriented` 節を持つ。

- トップレベル：`schema_version`、`capture_id`、`source`
- `unrotated` 節（`.bin`用）と `exif_oriented` 節（`rgb.jpg`と`depth.png`用）
  - `applies_to`
  - `coordinate_system`：それぞれ `sensor_native_raster_unrotated` と `exif_oriented_raster`
  - `exif_oriented.reference_image: "rgb.jpg"`：回転後Kの基準画像を示す。保存JPEGへの適用精度の確認を意味しない
  - `exif_oriented.derived_by: "AVDepthData.applyingExifOrientation"`
  - `intrinsic_matrix_column_major`：`[fx,0,0, 0,fy,0, cx,cy,1]`。数学表記では `[[fx,0,cx],[0,fy,cy],[0,0,1]]`
  - `intrinsic_matrix_reference_dimensions`：Kの画素単位の基準寸法（`unrotated` は4032×3024）
  - `lens_distortion_center`、`lens_distortion_lookup_table`、`inverse_lens_distortion_lookup_table`

利用時の注意：

- **Kは撮影ごとに変わる**。2026-11-17の実機15枚（通常撮影13件、12MP較正2枚）ではfxが約2817〜2938で、`lens_position_at_request` が大きいほど小さかった（0.365で2937.6、0.620で2862.1、0.765で2817.3）。主点も撮影ごとに動く（cx約1995〜2031、cy約1497〜1549）。固定値にせず、その撮影の値を使う。
- `exif_oriented` 節は `unrotated` 節を回転したものと一致する。基準寸法を W×H（4032×3024）として、実機で確認した対応は次のとおり。歪みLUTは同一。
  - Exif 1：同じ値
  - Exif 3：基準寸法は同じ。`cx' = W - cx`、`cy' = H - cy`（歪み中心も同じ式）
  - Exif 6：基準寸法は H×W。`fx' = fy`、`fy' = fx`、`cx' = H - cy`、`cy' = cx`（歪み中心も同じ式）
  - 検証器はExif 1・3・6でこの対応を照合する。Exif 8など他の向きは実機未確認のため照合しない。
- Depth画素で使う場合はKを `depth幅 / 4032`（= `depth高さ / 3024`）倍する。
- `rgb.jpg` と `depth.png` には `exif_oriented`、未回転の`.bin`には `unrotated` のKを参照する。保存JPEGにKを適用した精度は未検証。
- Depthマップはレンズ歪みを含むRGB画像に合わせて作られている。厳密な3D投影には歪みLUTの補正が必要である。
- JPEGとDepthの画素対応精度と、Kを保存JPEGへ適用したときの精度は実測で未検証（`capture.json` の `validation_status` に別々に記録）。

### メタデータ（`capture.json`）

| キー | 内容 |
| --- | --- |
| `schema_version`、`capture_id`、`capture_folder` | 形式番号3、撮影ID（UUID）、フォルダ名 |
| `device` | `model`、`ios_version` |
| `primary_capture` | 12MP RGB＋Depthの撮影。`requested_at_utc`、`camera_device_type`、`gravity`、取得できた場合の `captured_host_time_seconds` と `lens_position_at_request` |
| `primary_capture.rgb` | `file`、`width`、`height`、`exif_orientation: 1`、`source_exif_orientation`、`applied_exif_orientation`、`coordinate_system: "exif_oriented_raster"`、`lens_correction`、`calibration_file`、`calibration_section: "exif_oriented"`。`applied_exif_orientation`には元JPEGから実画素へ適用した向きを記録 |
| `primary_capture.depth` | `requested_format`、`active_format_at_capture`、`delivered_format`、`accuracy`、`filtered`、`calibration_file`。受信したDepth全体の属性 |
| `primary_capture.depth.disparity`、`metric_depth` | 各ファイルの `file`、寸法、`coordinate_system`、`calibration_section`、`format`（`fourcc`、`unit`、`sample_type`、`byte_order`、`row_layout`）。`metric_depth.derived_from: "disparity"` |
| `primary_capture.depth.png` | `file`、寸法、`coordinate_system`、`calibration_section`、`derived_from: "metric_depth"`、`applied_exif_orientation`、`format`（`encoding`、`unit`、`invalid_value`）、`zero_pixel_counts`（`invalid_metric_depth`、`out_of_mm_range`） |
| `followup_capture`（オプション） | 別撮影の48MP RGB。要求時刻、カメラ種別、`gravity`、`calibration: "not_captured"`、取得できた場合の撮影時刻・時間差・ズーム・レンズ位置 |
| `followup_capture.rgb` | JPEGのファイル名・実寸法・Exif向き・撮影方式・レンズ補正。`applied_exif_orientation` に保存画素へ焼き込んだ向きを記録（ProRAW現像ではDNGの向き、処理済みJPEGでは元JPEGのExif向き）。向きロック導入前の処理済みJPEGでは `1` |
| `primary_capture.orientation_lock`、`followup_capture.orientation_lock` | 撮影時の向きロック。`landscape`（横固定）、`portrait`（縦固定）、`auto`（端末の向きに従う）。`capture_rotation_angle_degrees` に撮影接続へ設定した回転角（0→Exif 1、90→Exif 6、180→Exif 3、270→Exif 8）を記録。向きロック導入前のv3データにはない |
| `validation_status` | Kの保存JPEGへの適用精度（`intrinsics_on_rgb_jpeg`）とRGB・Depth画素対応（`rgb_depth_pixel_alignment`）は `unverified`。重力のカメラ座標と保存ラスターの対応（`gravity_camera_frame_alignment`）は `verified_exif_1_3_6`。48MP追加時は別撮影との対応（`followup_rgb_depth_alignment: "unverified_separate_capture"`）も記録 |

`applied_exif_orientation` は、AVFoundationが出力したラスター（ProRAWではDNGのラスター）に対して、保存ラスターへ焼き込まれた回転を表す。v3の12MP RGBでは元JPEGの向きと同じ値を記録し、保存JPEGのExif Orientationを1にする。向き1の元JPEGだけは再エンコードせずに保存する。向き1以外のRGBは再エンコードされる。48MP追加撮影の処理済みJPEGも同様に回転する。v2の12MP JPEGはセンサー向きのままで、`applied_exif_orientation: 1`（初期データでは`null`）を記録していた。

48MP画像は12MP＋Depthセットの保存後に別撮影する。`requested_at_utc`は各写真の**要求時刻**である。`captured_host_time_seconds`は写真のタイムスタンプから求めたホスト時計の値で、UTCとして解釈しない。両写真の差を`seconds_after_primary_capture`に記録する。端末や被写体の動きにより、12MP画像・Depthと視点や構図が変わり得る。48MP用K・歪みLUTは取得していない。旧形式の `capture.json` には `schema_version` がなく、トップレベルに `rgb`、`depth_hdis`、`depth_hdep`、`depth`、オプションの `rgb_48mp` を持つ。検証器は両形式を受け付ける。

### 向きロック

画面右下のメニューで保存する向きを選ぶ。既定は「横固定」。

- **横固定**（`landscape`）：撮影回転角を0°に固定する。元JPEGはExif 1となり、全ファイルが再エンコードなしのセンサー向き横長ラスターで保存される。`rgb.jpg`・`depth.png`・`unrotated`/`exif_oriented`のK・`camera_frame`の向きがすべて一致する。
- **縦固定**（`portrait`）：撮影回転角を90°に固定する。元JPEGはExif 6となり、`rgb.jpg`と処理済み48MP JPEGは縦向きに回転・再エンコードして保存される。
- **自動**（`auto`）：端末の向き（`RotationCoordinator`）に従う。向きロック導入前と同じ動作。

固定ロックでは端末の持ち方を使わないため、床版下面のように光軸が鉛直に近い撮影でも向きが変わらない。プレビュー右上のバッジは保存される向きを示し、固定ロック中に端末を逆向きに持つと「逆さ」と赤く表示する（そのまま撮ると上下逆さまに保存される）。較正モードでも同じロックを使う。

### `gravity`

IMU（CoreMotionの `CMDeviceMotion.gravity`）を100 Hzで記録し、写真の撮影時刻に最も近いサンプルを保存する。単位はg（大きさ約1の方向ベクトル）。補助情報のため、取得できなくても撮影は失敗にしない。

| キー | 内容 |
| --- | --- |
| `available` | 取得できたか。`false` の場合は `reason` に理由を記録する |
| `device_frame` | 端末座標系：+xが右端、+yが上端、+zが画面から手前（縦持ちで画面を見た向き） |
| `camera_frame` | 背面カメラのセンサー向きラスター座標系：+xが右（列方向）、+yが下（行方向）、+zが光軸の前方。`unrotated` 較正・未回転の `depth_*.bin` と同じ座標系で、Exif向きに依存しない。v3の`rgb.jpg`と`depth.png`の画素へは `applied_exif_orientation` で対応づける |
| `sample_offset_seconds` | 採用したサンプルの時刻から写真の時刻を引いた差（±0.1秒以内のみ採用） |

`camera_frame = (-device.y, -device.x, -device.z)` は、端末筐体とセンサーの取り付けで決まる固定の対応である（縦持ちJPEGのExif向き6から導いた）。取得値の `device_frame` とサンプル時刻差も保持する。光軸と真上のなす角は `acos(-camera_frame.z)` で求められる。光軸が鉛直に近いとExif向きは直前の持ち方を引き継ぐ（天井向きでもExif 6だった）が、`camera_frame` はExifに依存しないため有効である。`.bin`による解析では「未回転ラスター＋`unrotated` のK＋`camera_frame`」を基準系にする。v3の回転後JPEG・PNGと組み合わせる場合は画像面内の重力成分にも同じ向き変換を適用する。

2026-11-17の実機確認（`validation_status.gravity_camera_frame_alignment: "verified_exif_1_3_6"`）では、Exifを適用しない画像でシーンの下が `(camera_frame.x, camera_frame.y)` の向きになることを確かめた。

| 持ち方 | Exif | `camera_frame` |
| --- | :---: | --- |
| 縦持ちで壁に向ける | 6 | ≈ (1, 0, 0)：未回転ラスターの右が下 |
| 右端が上の横持ち | 1 | ≈ (0, 1, 0)：未回転ラスターの下が下 |
| 左端が上の横持ち | 3 | ≈ (0, -1, 0)：未回転ラスターの上が下 |
| 天井へ真上に向ける | 6 | ≈ (0, 0, -1)：真上から約7° |

床版下面を見上げると `acos(-camera_frame.z)` が約0°になる。縦持ちの逆さ（Exif 8）は未撮影だが、対応はセンサーに固定されたものでExifに依存しない。

## 較正撮影

### ファイル構成

較正フォルダには、`rgb_12mp_0001.jpg`（48MPでは`rgb_48mp_0001.jpg`）から始まる連番のJPEGと、同名のJSONを1組ずつ保存する。Depthファイルは含まない。フォルダ名の解像度と画像名の解像度は一致し、連番は`0001`から欠番なく続く。

| 解像度 | カメラ | 撮影方式 |
| --- | --- | --- |
| 12MP | 通常撮影と同じLiDARカメラ・JPEG/Depth配信設定 | 処理済みJPEG（Depthは保存しない） |
| 48MP | 通常の48MP追加撮影と同じ広角カメラ | ProRAW優先・同じ現像処理。非対応端末では処理済みJPEG |

### 較正用JSON（`rgb_XXmp_NNNN.json`）

| キー | 12MP | 48MP | 内容 |
| --- | :---: | :---: | --- |
| `file` | ○ | ○ | 対応するJPEG名 |
| `width`、`height`、`exif_orientation`、`coordinate_system` | ○ | ○ | JPEGの画素配列の寸法とExif向き。`coordinate_system`は`encoded_jpeg_raster`。48MP ProRAW由来JPEGでExifタグが無ければ `exif_orientation` は `null` |
| `applied_exif_orientation` | ○ | ○ | 保存ラスターに焼き込まれた回転。処理済みJPEG（12MPと非対応端末の48MP）は `1`、ProRAWではDNGから読み取って現像時に適用した向き。12MPでは `apple_calibration` のKを回転せずにそのままJPEGの画素へ当てられることを示す |
| `requested_at_utc` | ○ | ○ | 撮影要求時刻 |
| `captured_host_time_seconds` | △ | △ | 撮影時のホスト時計値（取得できた場合） |
| `source_method`、`lens_correction` | ○ | ○ | 撮影方式と[レンズ補正の扱い](#lens_correctionの定義) |
| `camera_device_type`、`device_model`、`ios_version` | ○ | ○ | 端末情報 |
| `lens_position_at_request` | ○ | ○ | 撮影要求時のレンズ位置（0〜1）。固定値ではなく記録値 |
| `zoom_factor_at_request` | — | ○ | 撮影要求時のズーム倍率 |
| `apple_calibration` | ○ | — | その写真と同時に届いた`AVDepthData.cameraCalibrationData`（下記） |

○は常に記録、△は取得できた場合のみ、—は記録しない。

`apple_calibration`は`depth_calibration.json`の`unrotated`節（旧`native`節）と同じ較正値の形式（K、Kの基準寸法4032×3024、歪み中心、歪みLUTと逆LUT）で、`applies_to`は対応するJPEG名、`source`は`AVDepthData.cameraCalibrationData`、`coordinate_system`は`encoded_jpeg_raster_unrotated`（Exif回転前のJPEG画素配列）である。チェッカーボードから推定した較正値と、Appleが撮影ごとに出す値を画像単位で比べるために使う。このデータが届かない写真は保存失敗とする。48MP較正ではAppleの較正データを取得していない。較正値の推定と精度検証はアプリ外で行う。

## `lens_correction`の定義

| 値 | 対象 | 意味 |
| --- | --- | --- |
| `system_processed` | 通常の12MP RGB、12MP較正、処理済みJPEGによる48MP撮影 | カメラと写真出力の歪み補正設定はオフにするが、システムのJPEG処理後の幾何が完全に未補正とは証明していない |
| `disabled` | ProRAWから現像した48MP JPEG | `CIRAWFilter.isLensCorrectionEnabled = false`を明示して現像した |

## 保存処理と途中終了

保存先には、ZIP作成が完了した撮影だけを確定データとして残す。

| 対象 | 撮影中の印 | 確定するタイミング | 確定前にアプリが終了した場合 |
| --- | --- | --- | --- |
| 通常撮影（12MPのみ） | `Captures/.pending-<UUID>/`（書き込み用の作業フォルダ） | 6ファイルが揃い、完成フォルダへ移した時点。ZIPはその直後に作る | 作業フォルダを次回起動時に削除する |
| 48MP追加撮影 | `Captures/.pending-followup-capture_<日時>` | 48MP写真の追記またはその失敗の後、ZIP作成に成功した時点 | その撮影1回分（12MP＋Depthを含むフォルダとZIP）を次回起動時に削除する |
| 較正撮影 | `Calibration/.pending-calibration_<…>` | 「通常撮影に戻る」でZIPを1回作り、成功した時点 | そのセッションのフォルダとZIPを次回起動時に削除する |

48MP追加撮影に失敗した場合は、6ファイルのZIPを作って確定する。ZIP作成に失敗した場合は、アプリを終了するまで「ZIPを再作成」（較正は「較正用ZIPを再作成」）で再試行できる。印が残ったまま終了すると、上の表のとおり削除される。通常撮影（12MPのみ）のフォルダは、ZIPがなくても再起動後に残り、再作成の候補になる。

ZIPは元ファイルを1 MBずつ読み、同じ保存先の`.pending-zip-<UUID>`へ順次書き込む。書き込み中にCRCを照合し、全件を書き終えてファイルを閉じた後に正式な`.zip`へ切り替える。再作成時は、新しいZIPが完成するまで既存のZIPを残す。そのため一時的に新旧両方の容量が必要になる。途中で終了した場合に残る一時ZIPは、次回起動時に削除する。

「ZIPを再作成」の候補には、現在のZIP作成処理でファイル構成を確認できるフォルダだけを表示する。

## 旧形式との互換

- `schema_version` がない通常撮影をv1として扱う。v1の`capture.json`はトップレベルに`rgb`、`depth_hdis`、`depth_hdep`、`depth`、任意の`rgb_48mp`を持ち、`depth_calibration.json`は`native` / `png_oriented`節を持つ。v2は未回転の12MP JPEG、v3は回転後の12MP JPEGを保存する。v2・v3とも`primary_capture` / 任意の`followup_capture`、`unrotated` / `exif_oriented`節を使う。検証器は全形式を受け入れる。
- 旧版の撮影フォルダ（日時のみのフォルダ名）は移動・改名しない。検証器も受け入れる。旧形式の較正フォルダも、画像名と対応するJSONが揃っていれば再作成の候補になる。
- 重力記録を追加する前の撮影には `gravity` がない。
- `rgb.lens_correction`と`rgb.lens_position_at_request`を追加する前の撮影には、これらのキーがない。
- 旧版の12MP較正JSONには、`apple_calibration`と`lens_position_at_request`がない。処理済みJPEGにも`lens_correction: "disabled"`と記録したものがある。検証器はどちらも受け入れるが、新規撮影では`system_processed`を記録する。
- 旧版の12MP較正JSONには`applied_exif_orientation`がなく、意味は`1`と同じ。実機確認前の48MP較正JSONでは、処理済みJPEGの`applied_exif_orientation`が`null`で、これも`1`と同じ。検証器はどちらも受け入れる。
