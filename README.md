# gsi2garmin

国土地理院ベクトルタイル提供実験データからGarminデバイス用の地図(gmapsupp.img)を作成するシェルスクリプトです。

## 使用法

~~~
./gsi2garmin.sh [-b 西,南,東,北] [-z ズーム] [-w 作業Dir] [-o 出力Dir] [-s 工程]
~~~

例) 関東周辺だけ作る
~~~
./gsi2garmin.sh -b 138.9,34.9,140.9,36.3
~~~
例) 全国 (既定値。タイル約10万枚以上・数十GBの作業領域・長時間が必要)
~~~
./gsi2garmin.sh
~~~
例) ダウンロード済みタイルから変換以降だけやり直す
~~~
./gsi2garmin.sh -b 138.9,34.9,140.9,36.3 -s convert,build
~~~

必要なもの: bash, curl, tar, gzip, python3 (+ python3-venv), java

足りない場合:  `sudo apt install curl python3 python3-venv`

mkgmap / splitter は自動でダウンロードします

(手持ちの jar を使う場合は MKGMAP_JAR / SPLITTER_JAR を指定)

## メモ

タイルダウンロード済み、全国、標高あり、建物なし
~~~
JAVA_XMX=32g BUILDINGS=0 ./gsi2garmin.sh -s convert,build
~~~

タイルダウンロード済み、全国、標高なし、建物なし
~~~bash
MAX_NODES=600000 JAVA_XMX=32g BUILDINGS=0 CONTOURS=0 ./gsi2garmin.sh -s convert,build
~~~

徒歩道なしにする場合は以下の部分でそれぞれ`return None`する。
~~~
    if kind == 1:
        t['highway'] = 'footway'                # 庭園路
    elif kind == 2:
        t['highway'] = 'path'                   # 徒歩道
    elif kind == 3:
        t['highway'] = 'steps'                  # 石段
~~~

## 出典

このスクリプトで作成された地図データは、国土地理院の「国土地理院ベクトルタイル提供実験」（最適化ベクトルタイル / バイナリベクトルタイル）を加工・編集して作成したものです。
実験提供データをもとに作成しているため、最新の状況や正確な位置と異なる場合があります。また、国土地理院が作成したものではありません。

* [国土地理院ベクトルタイル提供実験](https://github.com/gsi-cyberjapan/gsimaps-vector-experiment)
