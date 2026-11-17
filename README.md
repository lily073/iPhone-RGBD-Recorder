# RGBDRecorder

LiDAR搭載iPhoneで、1回の撮影からRGB写真、Depth、カメラ較正（内部パラメータK・歪み）、シャッター時の重力方向を保存するアプリです。オプションで48MPのRGB写真を追加撮影でき、チェッカーボードなどによる較正用の連続撮影モードもあります。RGBとDepthの画素単位の位置合わせ、3D投影精度は未検証です。

## 動作条件と起動

- LiDAR搭載iPhone、iOS 17以降
- 48MP追加撮影・48MP較正には、広角カメラの写真用形式で約48MPを選べる端末が必要です。ProRAWは必須ではなく、利用できる場合に優先します
- Xcodeで [`RGBDRecorder.xcodeproj`](RGBDRecorder/RGBDRecorder.xcodeproj) を開き、実機にビルドして起動
- 初回起動時にカメラ権限を許可

## 使い方

### 通常撮影

アプリは12MP写真（4032×3024）とFloat16 Depth（`hdep`）に対応するカメラ形式を選びます。この組み合わせを利用できない端末では撮影できません。プレビューをタップするとRGBとDepthが切り替わり、下の丸いボタンで撮影します。Depthプレビューでは近距離が明るく、遠距離が暗く、無効画素が市松模様になります。映像全体を表示するため、向きによって黒い余白が生じます。

「保存完了」の表示にZIPエラーが付いていなければ、撮影フォルダと転送用ZIPの保存が完了しています。ZIP作成に失敗した場合は「ZIPを再作成」から再試行できます。

### 48MP追加撮影

「48MP高解像度RGB追加撮影」をオンにすると、シャッター操作でまず12MP RGB＋Depthを撮り、続けて広角カメラで48MPを撮影します。ProRAW対応端末ではProRAWを優先し、RGB JPEGに変換して保存します。

- 追加撮影中はプレビューが止まります。**完了表示まで端末と被写体を動かさないでください。** 48MP画像は12MP＋Depthとは別の時刻に撮影した写真で、Depthとの画素単位の位置合わせは保証されません。
- 48MPが撮れなかった場合（45MP未満など）も、12MP＋Depthは保存されます。
- 完了後、LiDARプレビューの再開に約2秒かかり、その間は撮影できません。
- **追加撮影の完了前にアプリが終了すると、その撮影1回分（12MP＋Depthを含む）は次回起動時に破棄されます。** ZIP作成失敗と表示された場合は、アプリを終了する前に「ZIPを再作成」を押してください。

### 較正モード

画面左下の「較正モード」から12MPまたは48MPを選び、ボードの位置と傾きを変えながら複数枚撮影します。撮り終えたら、同じメニューの「通常撮影に戻る」を選ぶと、ZIPを作成して撮影セットを確定します。

- 12MPは通常撮影と同じカメラ設定で撮ります。各写真のJSONには、その写真に対してAppleが出したK・歪みLUTとレンズ位置が入るため、チェッカーボードから求めた較正値と1枚ずつ比較できます。
- 48MPは48MP追加撮影と同じカメラ設定で撮ります。Appleの較正データは得られません。
- **「通常撮影に戻る」を選ぶ前にアプリが終了すると、そのセッションの写真は次回起動時に破棄されます。** iOSは裏に回したアプリを終了することがあるため、較正中は他のアプリに切り替えないでください。
- ピントは固定していません。各写真のレンズ位置は記録しますが、較正値を本番写真に適用したときの精度は未検証です。
- 較正値の計算はアプリ外で行います。

## 保存ファイル

Filesの「このiPhone内 › RGBDRecorder」に次の4つの保存先が作られます。

```text
Captures/capture_<撮影日時>/
├── rgb.jpg                 元のJPEG
├── depth_hdis.bin          受信したFloat16視差（1/m）
├── depth_hdep.bin          変換したFloat16距離（m）
├── depth.png               Exif向きに回転した16-bit距離画像（mm、0は無効）
├── depth_calibration.json  RGB広角カメラの較正（未回転用・PNG向け）
├── capture.json            撮影条件、寸法、形式、重力方向、各ファイルの情報
└── rgb_48mp.jpg            48MP追加撮影に成功した場合のみ
Exports/capture_<撮影日時>.zip                         上記フォルダのZIP
Calibration/calibration_<12|48>mp_<開始日時>/           較正用JPEGとJSON（rgb_12mp_0001.jpg など）
CalibrationExports/calibration_<12|48>mp_<開始日時>.zip  較正用フォルダのZIP
```

ZIPには同名のフォルダが1つ入り、`__MACOSX` や `._` ファイルは含みません。較正のKはDepthが位置合わせされたRGB広角カメラのKで、撮影ごとに値が変わります。値・座標系・較正・重力方向・途中終了時の扱いの詳細は[保存形式](docs/STORAGE_FORMAT.md)を参照してください。

## PCでの検証

ZIPをWindowsなどに転送し、Python 3で次を実行します。撮影フォルダや較正フォルダも指定できます。

```sh
python3 tools/verify_capture.py path/to/capture.zip
```

通常撮影では、ZIPのCRCとファイル構成、JPEGの寸法・Exif、Float16画素数、Depth PNGの画素値・回転、較正情報、重力方向を確認します。較正撮影では、JPEGとJSONの組、フォルダ名と画像名の解像度、`0001`からの連番、Appleの較正データとレンズ位置を確認します。旧形式のデータも検証できます。macOSのFinderが作る`.DS_Store`はフォルダ検証時に無視しますが、ZIP内の余分なファイルはエラーにします。実機で確認した結果と未検証項目は[実機検証](docs/VALIDATION.md)に記録しています。

## リポジトリ構成

| 場所 | 内容 |
| --- | --- |
| `RGBDRecorder/RGBDRecorderApp.swift` | SwiftUI画面 |
| `RGBDRecorder/RGBDRecorder.swift` | LiDARカメラの設定、12MP撮影、状態 |
| `RGBDRecorder/Preview.swift` | RGB・Depthプレビュー（表示の切替、回転、ライブDepth画像） |
| `RGBDRecorder/HighResolutionCapture.swift` | 48MP撮影とLiDAR撮影への復帰 |
| `RGBDRecorder/CalibrationMode.swift` | 較正モードの開始・撮影・終了とZIP再作成 |
| `RGBDRecorder/DepthEncoding.swift` | 保存用Depth変換とPNG化 |
| `RGBDRecorder/CameraCalibrationJSON.swift` | Appleの較正データ（K・歪みLUT）のJSON化 |
| `RGBDRecorder/ProRAWConversion.swift` | ProRAWから48MP JPEGへの変換 |
| `RGBDRecorder/MotionRecorder.swift` | シャッター時の重力方向（IMU） |
| `RGBDRecorder/CaptureStore.swift` | 通常撮影・48MP追加撮影の保存、途中終了時の破棄、ZIP再作成 |
| `RGBDRecorder/CalibrationStore.swift` | 較正撮影の保存、途中終了時の破棄、ZIP作成 |
| `RGBDRecorder/StoreSupport.swift` | 保存処理の共通関数（保存先、日時表記、JSON書き込み、端末名） |
| `RGBDRecorder/CleanZIPWriter.swift` | 転送用ZIPの生成とファイル構成の確認 |
| `tools/verify_capture.py` | 保存データのPC側検証 |
| `docs/` | [保存形式](docs/STORAGE_FORMAT.md)、[現行版の検証結果](docs/VALIDATION.md)、[過去の記録](docs/archive/README.md) |
