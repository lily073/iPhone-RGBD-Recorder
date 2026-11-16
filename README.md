# RGBDRecorder

LiDAR搭載iPhoneで、1回の撮影からRGB写真、Depth、カメラ較正（内部パラメータK・歪み）、シャッター時の重力方向を保存するアプリです。RGBとDepthのライブプレビューを切り替えられます。RGBとDepthの画素単位の位置合わせ、3D投影精度は未検証です。

## 動作条件と起動

- LiDAR搭載iPhone、iOS 17以降
- Xcodeで [`RGBDRecorder.xcodeproj`](RGBDRecorder/RGBDRecorder.xcodeproj) を開き、実機にビルドして起動
- 初回起動時にカメラ権限を許可

アプリは12MP写真（4032×3024）とFloat16 Depth（`hdep`）に対応するカメラ形式を選びます。この組み合わせを利用できない端末では撮影できません。画面のプレビューをタップするとRGBとDepthが切り替わり、下の丸いボタンで撮影します。Depthプレビューでは近距離が明るく、遠距離が暗く、無効画素が市松模様になります。映像全体を表示するため、向きによって黒い余白が生じます。

対応端末では「48MP高解像度RGB追加撮影」をオンにできます。シャッター操作でまず従来の12MP RGB＋Depthを保存し、その後、広角カメラで48MPを追加撮影します。Apple ProRAW対応端末ではProRAWを優先し、Core Imageで48MP RGB JPEGを生成します。非対応端末では通常JPEGを試します。追加撮影中はプレビューが一時停止するため、完了表示まで端末と被写体を動かさないでください。ProRAWが12MPで返った場合は1回再撮影し、それでも45MP未満なら追加撮影失敗として扱います。追加撮影に失敗しても先に保存した12MP＋Depthセットは残ります。

「保存完了」または「48MP追加撮影・保存完了」が表示された撮影は、撮影フォルダへの保存が完了しています。ZIP作成に失敗した場合は画面に表示され、撮影フォルダは残ります。「ZIPを再作成」で転送用ZIPを作り直せます。

## 保存ファイル

Filesの「このiPhone内 › RGBDRecorder」には、通常撮影用の`Captures`・`Exports`と、較正用の`Calibration`・`CalibrationExports`の4つの保存先が作られます。ZIPには同名の撮影フォルダが1つ入ります。

```text
Captures/capture_<撮影日時>/
├── rgb.jpg                 元のJPEG
├── depth_hdis.bin          受信したFloat16視差（1/m）
├── depth_hdep.bin          変換したFloat16距離（m）
├── depth.png               Exif向きに回転した16-bit距離画像（mm、0は無効）
├── depth_calibration.json  RGB広角カメラの較正（未回転用・PNG向け）
└── capture.json            撮影条件、寸法、形式、重力方向、各ファイルの情報
Exports/capture_<撮影日時>.zip       上記フォルダと6ファイルをまとめたZIP
Calibration/calibration_12mp_<開始日時>/  較正用12MPのJPEGとJSON
Calibration/calibration_48mp_<開始日時>/  較正用48MPのJPEGとJSON
CalibrationExports/calibration_<解像度>mp_<開始日時>.zip  較正用フォルダのZIP
```

48MP追加撮影に成功した場合は同じフォルダとZIPに `rgb_48mp.jpg` が加わり、`capture.json` に `rgb_48mp` 節を記録します。この画像は**別の時刻に撮影した写真**で、Depthとの画素単位の位置合わせや撮影位置の一致は保証されません。48MPを追加する場合、ZIPは追加撮影後に作ります。48MP撮影に失敗した場合は12MP＋DepthだけのZIPを作ります。ZIP作成だけに失敗した場合は「ZIPを再作成」を押してください。

## 12MP・48MP較正用の撮影

画面左下の「較正モード」から12MPまたは48MPを選びます。12MPは通常撮影と同じLiDARカメラ・JPEG設定で撮り、`rgb_12mp_0001.jpg` と同名のJSONを保存します。48MPは広角カメラのセッションを開いたままProRAW優先で撮り、`rgb_48mp_0001.jpg` と同名のJSONを保存します。保存先はそれぞれ `Documents/Calibration/calibration_12mp_<開始日時>/` と `calibration_48mp_<開始日時>/` です。撮影のたびに同名のZIPを `Documents/CalibrationExports/` に更新します。Depthファイルは作りません。ボードの位置と傾きを変えて複数枚撮り、左下のメニューから通常撮影に戻ります。較正値の計算はアプリ外で行います。このモードの写真はDepthと対応する撮影セットではありません。

通常撮影のフォルダ名は `capture_yyyy-MM-dd_HH-mm-ss`、較正撮影は `calibration_12mp_yyyy-MM-dd_HH-mm-ss` または `calibration_48mp_yyyy-MM-dd_HH-mm-ss` です。日時は端末のローカル時刻で、同じ秒に重複すると `_2` などが付きます。通常撮影のIDは `capture.json` の `capture_id` に記録します。通常撮影は `.pending-<UUID>` 内で書き込み、6ファイルが揃ってから完成フォルダに移します。ZIPには `__MACOSX` や `._` ファイルを含めません。旧版の日時のみの撮影フォルダと較正フォルダは移動しません。

実機では `hdep` を要求しても静止画コールバックで `hdis` が届いています。受信値を `depth_hdis.bin` に保存し、AVFoundationで `hdep` に変換して `depth_hdep.bin` と `depth.png` を作ります。`hdis` が届かない場合や変換できない場合は保存失敗になります。較正のKはDepthが位置合わせされたRGB広角カメラのKで、撮影ごとに値が変わります。詳細な値・座標系・較正・重力方向の定義は[保存形式](docs/STORAGE_FORMAT.md)を参照してください。

## PCでの検証

ZIPをWindowsなどに転送し、Python 3で次を実行します。撮影フォルダも指定できます。

```sh
python3 tools/verify_capture.py path/to/capture.zip
```

検証スクリプトはZIPのCRCとファイル構成、JPEGの寸法・Exif、Float16画素数、Depth PNGの画素値・回転、較正情報、重力方向を確認します。較正モードのフォルダとZIPも指定でき、JPEGとJSONの組を検査します。`.bin` は行の余白を除いたリトルエンディアンFloat16の連続配列です。実機で確認した結果と未検証項目は[実機検証](docs/VALIDATION_2026-11-16.md)に記録しています。

## リポジトリ構成

| 場所 | 内容 |
| --- | --- |
| `RGBDRecorder/RGBDRecorderApp.swift` | SwiftUI画面とRGBプレビュー |
| `RGBDRecorder/RGBDRecorder.swift` | カメラ設定、撮影制御、状態 |
| `RGBDRecorder/LiveDepthPreview.swift` | ライブDepth表示 |
| `RGBDRecorder/DepthEncoding.swift` | 保存用Depth変換と較正、PNG化 |
| `RGBDRecorder/MotionRecorder.swift` | シャッター時の重力方向（IMU） |
| `RGBDRecorder/CaptureStore.swift` | 撮影セットの保存 |
| `RGBDRecorder/CleanZIPWriter.swift` | 転送用ZIPの生成 |
| `tools/verify_capture.py` | 保存セットのPC側検証 |
| `docs/` | 現行の保存形式と実機検証。過去の調査は[archive](docs/archive/README.md) |
