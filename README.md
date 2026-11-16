# RGBDRecorder

LiDAR搭載iPhoneで、1回の撮影からRGB写真、Depth、カメラ較正（内部パラメータK・歪み）、シャッター時の重力方向を保存するアプリです。RGBとDepthのライブプレビューを切り替えられます。RGBとDepthの画素単位の位置合わせ、3D投影精度は未検証です。

## 動作条件と起動

- LiDAR搭載iPhone、iOS 17以降
- Xcodeで [`RGBDRecorder.xcodeproj`](RGBDRecorder/RGBDRecorder.xcodeproj) を開き、実機にビルドして起動
- 初回起動時にカメラ権限を許可

アプリは12MP写真（4032×3024）とFloat16 Depth（`hdep`）に対応するカメラ形式を選びます。この組み合わせを利用できない端末では撮影できません。画面のプレビューをタップするとRGBとDepthが切り替わり、下の丸いボタンで撮影します。Depthプレビューでは近距離が明るく、遠距離が暗く、無効画素が市松模様になります。映像全体を表示するため、向きによって黒い余白が生じます。

「保存完了: <撮影日時>」が表示された撮影だけが完成セットです。ZIP作成だけに失敗した場合は、その旨も画面に表示され、撮影フォルダは残ります。

## 保存ファイル

Filesの「このiPhone内 › RGBDRecorder」に次の2つが作られます。

```text
Captures/<撮影日時>/
├── rgb.jpg                 元のJPEG
├── depth_hdis.bin          受信したFloat16視差（1/m）
├── depth_hdep.bin          変換したFloat16距離（m）
├── depth.png               Exif向きに回転した16-bit距離画像（mm、0は無効）
├── depth_calibration.json  RGB広角カメラの較正（未回転用・PNG向け）
└── capture.json            撮影条件、寸法、形式、重力方向、各ファイルの情報
Exports/<撮影日時>.zip       上記フォルダと6ファイルをまとめたZIP
```

フォルダ名はローカル時刻の `yyyy-MM-dd_HH-mm-ss` で、同じ秒に複数撮ると `_2` などが付きます。撮影IDは `capture.json` の `capture_id` に記録します。書き込みは `.pending-<UUID>` 内で行い、6ファイルが揃ってから完成フォルダに移します。ZIPには `__MACOSX` や `._` ファイルを含めません。

実機では `hdep` を要求しても静止画コールバックで `hdis` が届いています。受信値を `depth_hdis.bin` に保存し、AVFoundationで `hdep` に変換して `depth_hdep.bin` と `depth.png` を作ります。`hdis` が届かない場合や変換できない場合は保存失敗になります。較正のKはDepthが位置合わせされたRGB広角カメラのKで、撮影ごとに値が変わります。詳細な値・座標系・較正・重力方向の定義は[保存形式](docs/STORAGE_FORMAT.md)を参照してください。

## PCでの検証

ZIPをWindowsなどに転送し、Python 3で次を実行します。撮影フォルダも指定できます。

```sh
python3 tools/verify_capture.py path/to/capture.zip
```

検証スクリプトはZIPのCRCとファイル構成、JPEGの寸法・Exif、Float16画素数、Depth PNGの画素値・回転、較正情報、重力方向を確認します。`.bin` は行の余白を除いたリトルエンディアンFloat16の連続配列です。実機で確認した結果と未検証項目は[実機検証](docs/VALIDATION_2026-11-16.md)に記録しています。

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
