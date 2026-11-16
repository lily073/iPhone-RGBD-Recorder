# iPhone 17 Pro 実機撮影の確認結果（2026-11-14）

## 追記: hdep設定と静止画Depth（2026-11-15）

同じ端末のLiDARカメラで`activeDepthDataFormat`に`hdep`（DepthFloat16）を設定した実機プローブを確認した。起動後の実際の設定値は`hdep`で、12MP JPEGとDepthを同時取得した2回の静止画では`AVCapturePhoto.depthData.depthDataType`がいずれも`hdis`だった。撮影時刻は13:51:53 UTCと13:55:27 UTC。JPEGは両方4032×3024、DepthはExif回転後576×768だった。アプリが保存前にAVFoundationで変換した形式は両方`fdep`である。従って、この端末・設定で`AVCapturePhotoOutput`を使う限り、カメラ形式を`hdep`にしても写真コールバックの元Depthが`hdep`になるとは確認できず、今回の2件では`hdis`だった。プローブは起動後の設定を記録しているが、シャッター時点のカメラ設定は記録していない。現行アプリは`active_fourcc_at_capture`を追加して、その点を区別できるようにした。

以下は2026-11-14の診断結果。ここから先の「現在」「未解決」は当日の調査時点を指す。現行アプリの保存形式は[保存形式](../STORAGE_FORMAT.md)を参照。

端末: iPhone 17 Pro / iOS 26.6。RGBDProbe のDocumentsから、6条件を2セット、計12回の撮影結果を確認した。各結果のJPEGはJPEGシグネチャを持ち、`request.json` と `result_1.json` の撮影要求IDは一致した。

| 表示ボタン | 実際の要求最大寸法 | JPEG保存実寸 | Depthの実データ | RGB写真側の較正 |
|---|---:|---:|---|---|
| 12MP（オン・オフ各2回） | 4032×3024 | 4032×3024 = 12,192,768画素 | なし（選択フォーマットでDepth非対応） | なし |
| 24MP（オン・オフ各2回） | 8064×6048 | 4032×3024 = 12,192,768画素 | 空の0×0マップ、保存バイナリなし | なし |
| 48MP（オン・オフ各2回） | 8064×6048 | 4032×3024 = 12,192,768画素 | 768×576、`hdis`、884,736バイト | なし |

12MPと24MPのボタンには診断アプリのフォーマット選択ミスがあった。12MPはDepth非対応のフォーマットを選び、24MPは該当する24MP帯の寸法がないまま48MPの上限を要求した。確認したLiDAR仮想カメラの `supportedMaxPhotoDimensions` には4032×3024（約12.19MP）と8064×6048（約48.77MP）はあるが、24MP帯はない。修正版はDepth形式を持つ候補を選び、24MP帯の候補がなければ撮影しない。

48MPボタンで得た4回のDepthは `hdis`（16-bit floating-point disparity）、768×576、行ストライド1536バイト。単位は逆メートル（1/m）。`depthDataAccuracy` は4回とも `absolute`、フィルタリングは `false`。有限かつ正の値は各マップの約73〜83%。JPEGのExif orientationは全12回で6。Depthバイナリは回転・補間せずに保存されており、JPEG表示向きと同一視してはいけない。

Depth側較正は48MPボタンの4回すべてで存在した。Kは列優先で、ゼロ要素を省略して `fx=fy, cx, cy` を示す。参照寸法は各回4032×3024。Lens Distortion Lookup TableとInverse Lens Distortion Lookup Tableはいずれも各42個のFloat値があり、Lens Distortion Centerは各回 `(2015.5, 1511.5)`。全数値は各 `result_1.json` に保存されている。

| 撮影フォルダ時刻（UTC） | fx=fy | cx | cy |
|---|---:|---:|---:|
| 11:55:50 normal | 2866.7637 | 2003.8604 | 1517.7999 |
| 11:55:59 cal | 2870.3845 | 1994.8369 | 1512.7184 |
| 11:58:34 normal | 2887.9883 | 2004.4893 | 1515.1838 |
| 11:58:44 cal | 2889.2329 | 1999.9448 | 1510.9686 |

RGB写真側の `AVCapturePhoto.cameraCalibrationData` は全12回で `null`。LiDAR仮想カメラには構成カメラが1台だけと報告され、構成カメラ別写真配信と写真側較正配信の対応フラグが `false`。そのためUIの「RGB較正を要求」をオンにした6回も、APIへの較正要求は発行されていない。Depth側のKをJPEGのKとして流用する根拠は得られていない。（2026-11-16訂正：写真側較正は構成カメラ2台以上でしか配信されないためLiDARカメラでは常に`null`になり、根拠の欠如を意味しない。SDKは`AVDepthData.cameraCalibrationData`をDepthが位置合わせされたカメラの較正と定義しており、KはRGB広角カメラのKと解釈する。[保存形式](../STORAGE_FORMAT.md)参照）

少なくとも「1回の静止画撮影から12MP以上のJPEGとLiDAR Depthを同時取得」は48MPボタンの4回で実証された。実際のJPEGは約12.19MPで、24MPと48MPの保存は未達。RGB写真側の較正との同時取得も未達。

## 12MP再撮影（12:04:31 UTC）

修正版の12MP・較正オフで、JPEGは4032×3024（12,192,768画素）。`depthRequested=true`、`depthSupported=true` だったが、受信したDepthは `emptyMap` で有効なDepthバイナリも較正もなかった。選択された映像フォーマットは4032×3024。この撮影単独では同時取得を確認できない。原因は未確定。

次の診断版では、12MP写真をサポートする1920×1440の映像フォーマットを優先し、16-bit視差のDepthフォーマットを明示して、フォーマット変更後に2秒待ってから撮影するよう変更した。これは原因切り分けのための変更である。

## 調整後の12MP撮影（12:06:49 UTC）

上記の調整後、較正スイッチオフで1回撮影。JPEGは4032×3024（12,192,768画素）で、ファイル自体の形式と寸法も確認した。同じ撮影要求IDの結果に、有効なDepth 768×576、`hdis`（Float16視差、1/m）、`absolute`精度が保存された。Depthバイナリは884,736バイトで、有限かつ正の値は約80.27%。フォーマット変更と2秒待機のどちらが空マップの解消に寄与したかは、この1回の結果からは分からない。

指定したDepthフォーマット寸法は320×240だが、静止画結果のDepthマップ実寸は768×576。後者を保存データの寸法として扱い、前者から物理センサー解像度を推定しない。

Depth側較正は存在し、K（列優先）は `[2886.7939453125, 0, 0, 0, 2886.7939453125, 0, 2030.7305908203125, 1515.1724853515625, 1]`。参照寸法は4032×3024、Lens Distortion Lookup TableとInverse Lens Distortion Lookup Tableは各42個、Lens Distortion Centerは `(2015.75, 1511.75)`。RGB写真側較正は `null`。JPEGのExif orientationは6、歪み補正設定は両方オフ。要求IDと結果IDは一致した。

これにより、12MPボタンでも1回の静止画撮影で12MP以上のJPEGと有効なLiDAR Depthを同時取得できた。24MPまたは48MPの実保存寸法、およびRGB写真側較正の取得可否については従前の判定のまま。

## 代替カメラ構成のAPI調査

同じ実機で `alternative_camera_survey.json` を取得した。LiDARカメラは構成カメラ1台、構成カメラ別写真配信非対応、写真側較正配信非対応、Depth対応。Dual CameraとDual Wide Cameraは構成カメラ2台で、構成カメラ別写真配信を有効にした状態でも写真側較正配信とDepth配信の対応フラグは両方 `true`。ただしこれらのDepthはLiDARカメラからのDepthとは区別する必要がある。Triple Cameraは構成カメラ3台だが、調査した既定フォーマットでは構成カメラ別写真配信が有効化されず、写真側較正配信は非対応だった。

`AVCaptureMultiCamSession.isMultiCamSupported` は `true` だが、`supportedMultiCamDeviceSets` は Triple、Dual、Dual Wideの各単独セットのみを返し、LiDARカメラと他の背面カメラを含むセットはなかった。従って、この端末が報告するAVFoundation構成では、別の写真側較正対応カメラをLiDARカメラと同時入力にする経路も見つからなかった。現在のiOS 26.6とこのハードウェアで「1回の静止画要求から12MP以上のJPEG・LiDAR Depth・`AVCapturePhoto.cameraCalibrationData`をすべて受け取る」構成は確認できず、LiDAR仮想カメラの構成カメラ数とMultiCam対応セットからは成立しないと判断する。これは他のOS・端末・将来のAPIまで否定するものではない。

## 12MP超の未解決事項

LiDAR仮想カメラの `supportedMaxPhotoDimensions` は8064×6048（約48.77MP）も報告したが、以前その寸法を上限としてDepthありで撮ったJPEG実寸は4032×3024（約12.19MP）だった。`maxPhotoDimensions` は上限であり、実際の出力寸法を保証しない。24MP帯の寸法は報告されていない。従って、現時点では「Depthありで12MP超のJPEGを保存できる」とは言えない。

同じLiDARカメラ・JPEG・48MP上限についてDepthあり／Depthなしを別々に撮影し、JPEG実寸を比較した。Depthなしだけ高解像度になった場合は、元の同時取得要件を満たさない。

### 48MP上限のDepthあり・なし比較（12:46 UTC）

同じLiDAR仮想カメラ、JPEG、`maxPhotoDimensions=8064×6048` で出力パイプラインを停止・再構成して撮影した。JPEGファイル自体の寸法も確認した。

| 条件 | JPEG保存実寸 | LiDAR Depth | Depth側較正 |
|---|---:|---|---|
| Depthあり | 4032×3024 = 12,192,768画素 | 768×576、`hdis` | あり |
| Depthなし | 8064×6048 = 48,771,072画素 | なし | なし |

従って、JPEG単体なら48MP級を保存できるが、今回の `AVCapturePhotoOutput` によるLiDAR Depth同時撮影では12MP級までしか実測されていない。24MP帯の `supportedMaxPhotoDimensions` はLiDARカメラの全フォーマットに存在しないため、24MPを上限として直接要求できない。48MP上限を要求してもDepthありでは12MP級、Depthなしでは48MP級が返った。これにより、現在のJPEG＋LiDAR Depth同時撮影で24MPまたは48MPの実保存を達成したとは言えない。
