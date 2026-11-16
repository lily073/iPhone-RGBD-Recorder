# RGBDRecorder（RGB + LiDAR 静止画レコーダー）

独立したiPhoneアプリです。1回のシャッターでAVFoundationのJPEG、LiDAR Depth、Depth側較正を取得します。実機で確認済みの12MP同時撮影条件を基に、カメラのDepth形式に`hdep`を要求します。JPEGとDepthの画素位置合わせは未検証です。

旧名称はRGBDProbeです。アプリの識別子は`com.takahashi.rgbdrecorder`です。旧アプリ（`com.takahashi.rgbdprobe`）とは別アプリとしてインストールされ、旧アプリ内の`Captures`と`Exports`は自動で移りません。旧アプリを削除する前に、必要なZIPをFilesなどへ退避してください。

12MP写真に対応するカメラ形式の中から`hdep`（Float16）を選びます。静止画コールバックでは`hdis`が届く実機結果があるため、受信した`hdis`をそのまま保存し、AVFoundationで`hdep`へ変換したFloat16値も別に保存します。さらにそのメートル値からmm単位の`depth.png`を作ります。`hdis`以外が届いた場合や`hdep`への変換が使えない場合は保存失敗とします。`capture.json`の`depth.selected_fourcc`は設定を要求した形式、`active_fourcc_at_capture`は撮影時のカメラ設定、`source_fourcc`は実際に受け取った形式、`converted_fourcc`はPNG化に使った形式です。

## 撮影

1. `RGBDRecorder/RGBDRecorder.xcodeproj`をXcodeで開き、LiDAR搭載iPhoneで実行します。
2. カメラ権限を許可します。RGBプレビューをタップするとDepth表示に切り替わり、再度タップするとRGBに戻ります。どちらの表示でも画面下の丸い撮影ボタンを押せます。画面に「保存完了」と撮影日時名のフォルダが表示された場合だけ完成セットです。プレビューは映像全体を収めて表示するため、端末の向きによって周囲に黒い余白ができます。Depthは近距離を明るく、遠距離を暗く表示し、無効画素は白黒の市松模様で示します。
3. Filesの「このiPhone内 › RGBDRecorder › Captures › <撮影日時>」にある6ファイルを確認します。新しいフォルダ名は例として`2026-11-15_14-32-08`です。同じ秒に撮ると`_2`などが付きます。UUIDはJSON内の`capture_id`として残ります。

## Windowsなどへ送るZIP

撮影が成功すると「このiPhone内 › RGBDRecorder › Exports › <撮影日時>.zip」も作ります。ZIPには同じ名前の撮影フォルダとその6ファイルだけを入れ、`__MACOSX`や`._`で始まる付随ファイルを入れません。OneDriveの「ファイルをアップロード」から、このZIPを1ファイルとして選べます。

各セットには`rgb.jpg`（元のJPEG）、`depth_hdis.bin`（受信したFloat16視差、1/m）、`depth_hdep.bin`（変換後のFloat16距離、m）、`depth.png`（16-bitグレースケール、mm、0は無効）、`depth_calibration.json`、`capture.json`があります。較正JSONは1つで、`native`が未回転の2つの`.bin`用、`png_oriented`がExif向きに回転したPNG用です。形式は[保存形式](docs/STORAGE_FORMAT.md)の「現行アプリの新規撮影」に従います。JPEGとDepthの精密な画素位置合わせは未検証です。途中書き込みは`.pending-<UUID>`内で行い、6ファイルが揃ってから撮影日時名のフォルダに移動します。失敗した撮影は完成セットにしません。

PCではPython 3で`python tools/verify_capture.py <撮影日時>.zip`を実行すると、ZIPのCRCとファイル構成、JPEGの実寸とExif向き、Float16画素数、16-bit Depth PNGの実画素値と回転、較正ID・対象・基本値を確認できます。`.bin`は行の余白を除いたリトルエンディアンFloat16値の連続配列です。

現行6ファイル形式の縦・横撮影結果は[実機検証](docs/VALIDATION_2026-11-16.md)に記録しています。過去の調査は[実機結果](docs/DEVICE_FINDINGS_2026-11-14.md)、v2の輪郭比較は[重ね合わせ](docs/ALIGNMENT_CHECK_2026-11-15.md)を参照してください。画素単位の位置合わせと3D投影精度は未検証です。

## ソース構成

`RGBDRecorderApp.swift`は画面、`RGBDRecorder.swift`はカメラ設定と撮影コールバック、`LiveDepthPreview.swift`は表示専用のDepth変換、`DepthEncoding.swift`は保存用Depth変換とPNG化、`CaptureStore.swift`は6ファイル保存と撮影時のZIP作成、`CleanZIPWriter.swift`はZIPの書き出しを担当します。
