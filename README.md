# RGBDProbe（RGB + LiDAR 静止画レコーダー）

独立したiPhoneアプリです。1回のシャッターでAVFoundationのJPEG、LiDAR Depth、Depth側較正を取得します。実機で確認済みの12MP同時撮影構成を使います。JPEGとDepthの画素位置合わせは未検証です。

## 撮影

1. `RGBDProbe/RGBDProbe.xcodeproj`をXcodeで開き、LiDAR搭載iPhoneで実行します。
2. カメラ権限を許可し、「撮影して保存」を押します。画面に「保存完了」と撮影日時名のフォルダが表示された場合だけ完成セットです。
3. Filesの「このiPhone内 › RGBDProbe › Captures › <撮影日時>」にある4ファイルを確認します。新しいフォルダ名は例として`2026-11-15_14-32-08`です。同じ秒に撮ると`_2`などが付きます。UUIDはJSON内の`capture_id`として残ります。

## Windowsなどへ送るZIP

撮影が成功すると「このiPhone内 › RGBDProbe › Exports › <撮影日時>.zip」も作ります。ZIPには同じ名前の撮影フォルダとその4ファイルだけを入れ、`__MACOSX`や`._`で始まる付随ファイルを入れません。OneDriveの「ファイルをアップロード」から、このZIPを1ファイルとして選べます。既存のUUID名の撮影にはアプリ内の「保存済み撮影をZIP化」を一度押すと、未作成のZIPを作れます。既存フォルダの名前は変わりません。`Captures`内の4ファイルは従来どおり残ります。

各セットには`rgb.jpg`（元のJPEG）、`depth.png`（16-bitグレースケール、mm、0は無効）、`depth_calibration.json`、`capture.json`があります。形式は[保存形式](RGBDProbe/STORAGE_FORMAT_PROPOSAL.md)の「現行アプリの新規撮影」に従います。撮影時の端末の向きをJPEGのExifに設定し、DepthとDepth側較正には同じExif回転を適用します。`capture.json`に実際のExif向きとDepthへ適用した向きを記録します。JPEGとDepthの画素位置合わせは引き続き未検証です。途中書き込みは`.pending-<UUID>`内で行い、4ファイルが揃ってから撮影日時名のフォルダに移動します。失敗した撮影は完成セットにしません。

過去の実機調査は[実機結果](RGBDProbe/DEVICE_FINDINGS_2026-11-14.md)に残しています。v2の縦持ち・横持ち撮影では、[輪郭の重ね合わせ](RGBDProbe/ALIGNMENT_CHECK_2026-11-15.md)で大きな境界がおおむね一致しました。画素単位の位置合わせと3D投影精度は未検証です。
