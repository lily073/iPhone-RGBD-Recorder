# RGBD静止画の保存形式

## 現行アプリの新規撮影

1回の撮影で、`Documents/Captures/<撮影日時>/`に`rgb.jpg`、`depth_hdis.bin`、`depth_hdep.bin`、`depth.png`、`depth_calibration.json`、`capture.json`を保存する。フォルダ名は端末の現地時刻による`yyyy-MM-dd_HH-mm-ss`で、同じ秒に重複すると`_2`などを付ける。同名の転送用ZIPを`Documents/Exports/`にも作る。JPEGは元のバイト列を保存し、Exifの表示向きを保持する。2つの`.bin`と較正JSONの`native`節は未回転、PNGと`png_oriented`節はJPEGのExif向きを適用する。JPEGとDepthの精密な画素対応は未検証である。

`depth.png`は16-bit・1チャンネルのグレースケールPNG。画素値はmm単位で、`0`は無効。メートル値は有効画素の値を1000で割って求める。`capture.json`の`depth.unit`にも`mm`を記録する。

カメラには`hdep`（DepthFloat16）を要求する。写真コールバックから届いた`hdis`のビット列を`depth_hdis.bin`に保存し、`AVDepthData.converting(toDepthDataType:)`で得たFloat16メートル値を`depth_hdep.bin`に保存する。両ファイルは未回転で、各行の余白を除いた行優先・リトルエンディアンのFloat16配列とする。バイト数は`width * height * 2`。`hdis`以外が届いた場合や`hdep`変換が利用できない場合は成功セットにしない。`hdep`をExif回転した後、値を整数mmへ丸めて`depth.png`を作る。このPNGは元の視差値やFloat16距離を可逆に保持しない。

`depth_calibration.json`は1ファイルにまとめる。トップレベルに撮影IDと出所、`native`節に受信直後のDepth較正、`png_oriented`節にExif回転後のDepth較正を保存する。各節の`applies_to`には対応するファイル名を記す。どちらもDepth側の較正であり、RGB写真側の内部パラメータではない。

現在の`capture.json`には、撮影全体の`capture_id`、`capture_folder`、`captured_at_utc`、`device_model`、`ios_version`、`camera_device_type`、`depth_calibration_file`、`rgb_depth_alignment`を保存する。`rgb`には`file`、`width`、`height`、`exif_orientation`、`coordinate_system`を保存する。`depth`には`file`、`width`、`height`、`selected_fourcc`、`active_fourcc_at_capture`、`source_fourcc`、`converted_fourcc`、`encoding`、`unit`、`invalid_value`、`source_invalid_count`、`out_of_range_count`、`accuracy`、`filtered`、`applied_exif_orientation`、`coordinate_system`を保存する。`selected_fourcc`は設定を要求した形式、`active_fourcc_at_capture`は撮影時のカメラ設定、`source_fourcc`は静止画コールバックで実際に渡された形式である。幅と高さは各ファイルの実寸で、RGBの寸法はExif表示回転前のJPEG画素配列を指す。

追加の`depth_hdis`と`depth_hdep`には、それぞれ`file`、`width`、`height`、`fourcc`、`unit`、`sample_type`、`byte_order`、`row_layout`、`coordinate_system`、`calibration_file`、`calibration_section`を保存する。`depth_hdep.converted_from`は`depth_hdis.bin`を指す。2つの`.bin`の`calibration_section`は`native`、PNGの`depth.calibration_section`は`png_oriented`とする。従来の`depth`項目はPNGの情報を保持する。

現在の`depth_calibration.json`はトップレベルに`capture_id`と`source`を持つ。`native`と`png_oriented`の各節には`applies_to`、`intrinsic_matrix_column_major`、`intrinsic_matrix_reference_dimensions`（`width`、`height`）、`lens_distortion_center`（`x`、`y`）、`lens_distortion_lookup_table`、`inverse_lens_distortion_lookup_table`を保存する。Kの参照寸法は対象Depthの寸法とは異なり得る。Depth側のKをRGB写真のKとして扱わない。

両JSONに`schema_version`は保存しない。`capture.json`には`av_capture_request_id`、`av_resolved_request_id`、`photo_rotation_angle_degrees`、`depth.sample_type`、`depth.scale_to_meters`も保存しない。撮影要求IDの一致確認と写真の回転設定は撮影中に引き続き行う。旧形式のJSONは下の履歴に記す。

## 保存形式の履歴

[過去の保存形式と当時の読み出し例](archive/STORAGE_FORMAT_HISTORY.md)を参照。
