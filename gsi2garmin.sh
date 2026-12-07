#!/usr/bin/env bash
# =============================================================================
# gsi2garmin.sh
#   地理院ベクトルタイル(experimental_bvmap) から Garmin 用地図 gmapsupp.img を作る
#
#   1. 地理院ベクトルタイル (Mapbox Vector Tile / .pbf) をダウンロード
#   2. OSM XML に変換し、splitter で分割
#   3. mkgmap で gmapsupp.img を生成
#
# 使い方:
#   ./gsi2garmin.sh [-b 西,南,東,北] [-z ズーム] [-w 作業Dir] [-o 出力Dir] [-s 工程]
#
#   例) 関東周辺だけ作る
#     ./gsi2garmin.sh -b 138.9,34.9,140.9,36.3
#   例) 全国 (既定値。タイル約10万枚以上・数十GBの作業領域・長時間が必要)
#     ./gsi2garmin.sh
#   例) ダウンロード済みタイルから変換以降だけやり直す
#     ./gsi2garmin.sh -b 138.9,34.9,140.9,36.3 -s convert,build
#
# 必要なもの: bash, curl, tar, gzip, python3 (+ python3-venv), java
#   足りない場合:  sudo apt install curl python3 python3-venv
#   mkgmap / splitter は自動でダウンロードします
#   (手持ちの jar を使う場合は MKGMAP_JAR / SPLITTER_JAR を指定)
#
# 出典表記: 生成した地図を公開・配布する場合は国土地理院コンテンツ利用規約に従い
#   「国土地理院ベクトルタイル提供実験」等の出典を明示してください。
# =============================================================================
set -euo pipefail

# ----------------------------- 設定 (環境変数で上書き可) ----------------------
BBOX="${BBOX:-122.9,20.4,154.0,45.6}"   # 西,南,東,北 (既定: 日本全域)
ZOOM="${ZOOM:-14}"                      # 取得ズーム 14〜16 (16 が最も精密だが枚数は14の16倍)
WORKDIR="${WORKDIR:-$PWD/gsi2garmin-work}"
OUTDIR="${OUTDIR:-$PWD/output}"
STEPS="${STEPS:-download,convert,build}"

TILE_BASE_URL="${TILE_BASE_URL:-https://cyberjapandata.gsi.go.jp/xyz/experimental_bvmap}"
USE_MOKUROKU="${USE_MOKUROKU:-1}"       # 1: mokuroku(タイル一覧 約70MB)で存在するタイルだけ取得
DL_JOBS="${DL_JOBS:-4}"                 # 同時ダウンロード数 (地理院サーバに負荷をかけない値に)
DL_CHUNK="${DL_CHUNK:-50}"              # curl 1プロセスあたりのタイル数

BUILDINGS="${BUILDINGS:-1}"             # 1: 建物を含める (全国ではサイズが大きく増える)
CONTOURS="${CONTOURS:-1}"               # 1: 等高線を含める
ROUTE="${ROUTE:-1}"                     # 1: ルート検索用データを作る (一方通行等の情報は無い)
CODE_PAGE="${CODE_PAGE:-932}"           # 932: Shift_JIS(日本語対応機種)。非対応機種は文字化けする
FAMILY_ID="${FAMILY_ID:-6324}"
MAP_ID="${MAP_ID:-63240001}"
MAP_NAME="${MAP_NAME:-GSI Japan}"
MAX_NODES="${MAX_NODES:-1200000}"       # splitter の1タイルあたり最大ノード数
JAVA_XMX="${c:-4g}"
JOBS="${JOBS:-$(nproc)}"

MKGMAP_URL="${MKGMAP_URL:-https://www.mkgmap.org.uk/download/mkgmap-latest.tar.gz}"
SPLITTER_URL="${SPLITTER_URL:-https://www.mkgmap.org.uk/download/splitter-latest.tar.gz}"
MKGMAP_JAR="${MKGMAP_JAR:-}"
SPLITTER_JAR="${SPLITTER_JAR:-}"

usage() { sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

while getopts "b:z:w:o:s:h" opt; do
  case "$opt" in
    b) BBOX="$OPTARG" ;;
    z) ZOOM="$OPTARG" ;;
    w) WORKDIR="$OPTARG" ;;
    o) OUTDIR="$OPTARG" ;;
    s) STEPS="$OPTARG" ;;
    h) usage 0 ;;
    *) usage 1 ;;
  esac
done

log()  { printf '\033[1;32m[%s]\033[0m %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
warn() { printf '\033[1;33m[警告]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[エラー]\033[0m %s\n' "$*" >&2; exit 1; }
has_step() { [[ ",$STEPS," == *",$1,"* ]]; }

[[ "$ZOOM" =~ ^1[4-6]$ ]] || die "ZOOM は 14〜16 を指定してください (指定値: $ZOOM)"
[[ "$BBOX" =~ ^-?[0-9.]+,-?[0-9.]+,-?[0-9.]+,-?[0-9.]+$ ]] || die "BBOX の書式が不正です: $BBOX"
for c in curl tar gzip python3 java; do
  command -v "$c" >/dev/null || die "$c が見つかりません"
done

mkdir -p "$WORKDIR" "$OUTDIR"
WORKDIR="$(cd "$WORKDIR" && pwd)"
OUTDIR="$(cd "$OUTDIR" && pwd)"
TILE_DIR="$WORKDIR/tiles"
TOOLS_DIR="$WORKDIR/tools"
PLAN_DIR="$WORKDIR/plan"
PARTS_DIR="$WORKDIR/osm-parts"
SPLIT_DIR="$WORKDIR/split"
IMG_DIR="$WORKDIR/img"
OSM_FILE="$WORKDIR/gsi.osm.gz"
VENV="$WORKDIR/venv"
PY="$VENV/bin/python"
mkdir -p "$TILE_DIR" "$TOOLS_DIR" "$PLAN_DIR"

# ----------------------------- 埋め込み Python スクリプト ----------------------
# (1) タイル一覧の作成と curl 用設定ファイルの生成 (標準ライブラリのみ)
cat > "$TOOLS_DIR/plan_tiles.py" <<'PYEOF'
import argparse, gzip, math, os, sys

ap = argparse.ArgumentParser()
ap.add_argument('--bbox', required=True)
ap.add_argument('--zoom', type=int, required=True)
ap.add_argument('--tile-dir', required=True)
ap.add_argument('--base-url', required=True)
ap.add_argument('--plan-dir', required=True)
ap.add_argument('--mokuroku', default='')
ap.add_argument('--chunk', type=int, default=50)
a = ap.parse_args()

w, s, e, n = (float(v) for v in a.bbox.split(','))
if not (w < e and s < n):
    sys.exit('BBOX は 西,南,東,北 の順で指定してください')
z = a.zoom
N = 1 << z

def tx(lon):
    return min(N - 1, max(0, int((lon + 180.0) / 360.0 * N)))

def ty(lat):
    lat = min(85.0511, max(-85.0511, lat))
    r = math.radians(lat)
    return min(N - 1, max(0, int((1.0 - math.asinh(math.tan(r)) / math.pi) / 2.0 * N)))

x0, x1, y0, y1 = tx(w), tx(e), ty(n), ty(s)
tiles = []
if a.mokuroku:
    prefix = '%d/' % z
    with gzip.open(a.mokuroku, 'rt', encoding='ascii', errors='replace') as f:
        for line in f:
            if not line.startswith(prefix):
                continue
            try:
                p = line.split(',', 1)[0].split('/')
                x, y = int(p[1]), int(p[2].split('.')[0])
            except (IndexError, ValueError):
                continue
            if x0 <= x <= x1 and y0 <= y <= y1:
                tiles.append((y, x))
    if not tiles:
        sys.exit(3)          # mokuroku から1枚も得られない -> 呼び出し側で総当たりに切替
else:
    tiles = [(y, x) for y in range(y0, y1 + 1) for x in range(x0, x1 + 1)]
tiles.sort()

os.makedirs(a.plan_dir, exist_ok=True)
for fn in os.listdir(a.plan_dir):
    if fn.startswith('dl-') and fn.endswith('.cfg'):
        os.remove(os.path.join(a.plan_dir, fn))

todo = []
with open(os.path.join(a.plan_dir, 'tiles.txt'), 'w') as f:
    for y, x in tiles:
        f.write('%d %d\n' % (x, y))
        path = os.path.join(a.tile_dir, str(z), str(x), '%d.pbf' % y)
        if not (os.path.isfile(path) and os.path.getsize(path) > 0):
            todo.append((x, y, path))

for i in range(0, len(todo), a.chunk):
    with open(os.path.join(a.plan_dir, 'dl-%07d.cfg' % (i // a.chunk)), 'w') as f:
        for x, y, path in todo[i:i + a.chunk]:
            f.write('url = "%s/%d/%d/%d.pbf"\noutput = "%s"\n' % (a.base_url, z, x, y, path))

print('%d %d' % (len(tiles), len(todo)))
PYEOF

# (2) ベクトルタイル -> OSM XML 変換
cat > "$TOOLS_DIR/mvt2osm.py" <<'PYEOF'
"""地理院ベクトルタイル(MVT) を mkgmap 標準スタイルで描画できる OSM XML に変換する。

出力は nodes / ways / relations の3ファイル(gzip)。ID は通し番号なので、
この順に連結すれば「ソート済み OSM XML」になる。
地物コード(ftCode)等は https://maps.gsi.go.jp/help/pdf/vector/dataspec.pdf を参照。
"""
import argparse, gzip, math, os, subprocess, sys
import multiprocessing as mp
from xml.sax.saxutils import quoteattr

import mapbox_vector_tile
from shapely.geometry import shape, box
try:
    from shapely.validation import make_valid
except ImportError:                                   # 古い shapely
    def make_valid(g):
        return g.buffer(0)

# ---------------------------------------------------------------- タグ対応表
# 記号(symbol レイヤ) ftCode -> OSM タグ。必要に応じて編集してください。
SYMBOL_TAGS = {
    3202: {'amenity': 'courthouse'},            # 裁判所
    3205: {'amenity': 'townhall'},              # 市役所・東京都の区役所
    3206: {'amenity': 'townhall'},              # 町村役場・政令指定都市の区役所
    3211: {'amenity': 'police'},                # 交番
    3212: {'amenity': 'school'},                # 高等学校・中等教育学校
    3213: {'amenity': 'school'},                # 中学校
    3214: {'amenity': 'school'},                # 小学校
    3215: {'amenity': 'nursing_home'},          # 老人ホーム
    3216: {'tourism': 'museum'},                # 博物館
    3217: {'amenity': 'library'},               # 図書館
    3218: {'amenity': 'post_office'},           # 郵便局
    3221: {'man_made': 'tower'},                # 灯台
    3231: {'amenity': 'place_of_worship', 'religion': 'shinto'},    # 神社
    3232: {'amenity': 'place_of_worship', 'religion': 'buddhist'},  # 寺院
    3241: {'amenity': 'police'},                # 警察署
    3242: {'amenity': 'fire_station'},          # 消防署
    3243: {'amenity': 'hospital'},              # 病院
    4101: {'man_made': 'tower'},                # 煙突
    4104: {'historic': 'memorial'},             # 記念碑
    6331: {'natural': 'spring'},                # 温泉
    6341: {'historic': 'ruins'},                # 史跡・名勝・天然記念物
    6342: {'historic': 'ruins'},                # 城跡
    8105: {'man_made': 'tower'},                # 電波塔
}
RAIL_BY_RTCODE = {
    '40203': {'railway': 'subway'},             # 地下鉄
    '40204': {'railway': 'tram'},               # 路面電車
    '40206': {'aerialway': 'cable_car'},        # 索道 (標準スタイルでは描画されない)
    '40217': {'railway': 'light_rail'},         # 特殊鉄道
}


def toint(v, default=-1):
    try:
        return int(float(v))
    except (TypeError, ValueError):
        return default


def road_tags(p):
    ft = toint(p.get('ftCode'), 2701)
    sub = ft % 100 if 2700 <= ft < 2800 else 1
    kind, state = sub // 10, sub % 10
    t = {}
    if kind == 1:
        return None #t['highway'] = 'footway'                # 庭園路
    elif kind == 2:
        return None #t['highway'] = 'path'                   # 徒歩道
    elif kind == 3:
        return None #t['highway'] = 'steps'                  # 石段
    else:
        rd, wd = toint(p.get('rdCtg')), toint(p.get('rnkWidth'))
        if toint(p.get('motorway')) == 1 or rd == 3:
            t['highway'] = 'motorway'           # 高速道路
            t['oneway'] = 'no'                  # 進行方向は不明なので一方通行にしない
        elif rd == 0:
            t['highway'] = 'trunk'              # 国道
        elif rd == 1:
            t['highway'] = 'secondary'          # 都道府県道
        elif wd in (3, 4):
            t['highway'] = 'tertiary'           # 幅員13m以上
        elif wd == 2:
            t['highway'] = 'unclassified'       # 5.5m〜13m
        elif wd == 1:
            t['highway'] = 'residential'        # 3m〜5.5m
        elif wd == 0:
            t['highway'] = 'service'            # 3m未満
        else:
            t['highway'] = 'unclassified'
        if toint(p.get('tollSect')) == 1:
            t['toll'] = 'yes'
        ref = toint(p.get('nRNo'))
        if ref > 0:
            t['ref'] = str(ref)
    if state == 3:
        t['bridge'] = 'yes'
    elif state == 4:
        t['tunnel'] = 'yes'
    elif state == 2:
        t['covered'] = 'yes'                    # 雪覆い
    return t


def rail_tags(p):
    t = dict(RAIL_BY_RTCODE.get(str(p.get('rtCode', ''))[:5], {'railway': 'rail'}))
    st = toint(p.get('railState'), 0)
    if st == 1:
        t['bridge'] = 'yes'
    elif st in (2, 3):
        t['tunnel'] = 'yes'
    elif st == 5 and 'railway' in t:
        t['railway'] = 'disused'                # 運休中
    return t


def contour_tags(p):
    ft = toint(p.get('ftCode'))
    if 7370 <= ft < 7380:                       # 等深線は使わない
        return None
    t = {'contour': 'elevation'}
    alti = toint(p.get('alti'), None)
    if alti is None:
        t['contour_ext'] = 'elevation_minor'
        return t
    t['ele'] = str(alti)
    if alti % 100 == 0:
        t['contour_ext'] = 'elevation_major'
    elif alti % 50 == 0:
        t['contour_ext'] = 'elevation_medium'   # 計曲線
    else:
        t['contour_ext'] = 'elevation_minor'    # 主曲線
    return t


def label_tags(p):
    name = p.get('knj')
    if not name:
        return None
    c = toint(p.get('annoCtg'))
    if 100 <= c < 200:
        t = {'place': 'city' if c == 140 else 'town'}     # 行政名
    elif 200 <= c < 300:
        t = {'place': 'suburb'}                           # 居住地名
    elif c == 311:
        t = {'natural': 'peak'}                           # 山
    elif c == 352:
        t = {'place': 'island'}                           # 島
    elif c in (411, 412, 413, 421):
        return None                                       # 道路名・路線名(線に沿う注記)は省略
    else:
        t = {'place': 'hamlet'}                           # その他の注記(河川・湖・施設名等)
    t['name'] = str(name)
    return t


def tags_for(layer, gtype, p, opt):
    """レイヤ名・図形種別(P/L/A)・属性 から OSM タグを返す。使わない地物は None。"""
    if layer == 'road':
        return road_tags(p) if gtype == 'L' else None
    if layer == 'railway':
        return rail_tags(p) if gtype == 'L' else None
    if layer == 'building':
        return {'building': 'yes'} if gtype == 'A' and opt['buildings'] else None
    if layer in ('waterarea', 'lake'):
        return {'natural': 'water'} if gtype == 'A' else None
    if layer == 'river':
        return {'waterway': 'stream'} if gtype == 'L' else None
    if layer == 'contour':
        return contour_tags(p) if gtype == 'L' and opt['contours'] else None
    if layer == 'boundary':
        if gtype != 'L':
            return None
        ft = toint(p.get('ftCode'))
        if ft == 1211:                                    # 都府県界・振興局界
            return {'boundary': 'administrative', 'admin_level': '4'}
        if ft == 1212:                                    # 市区町村界
            return {'boundary': 'administrative', 'admin_level': '6'}
        return None
    if layer == 'structurel':
        if gtype == 'L' and toint(p.get('ftCode')) == 8202:
            return {'power': 'line'}                      # 送電線
        return None
    if layer == 'landforma':
        if gtype != 'A':
            return None
        ft = toint(p.get('ftCode'))
        if ft == 7401:
            return {'natural': 'wetland'}                 # 湿地
        if ft == 7402:
            return {'natural': 'glacier'}                 # 万年雪
        return None
    if layer == 'symbol':
        if gtype != 'P':
            return None
        t = SYMBOL_TAGS.get(toint(p.get('ftCode')))
        if t is None:
            return None
        t = dict(t)
        name = p.get('name') or p.get('knj')
        if name:
            t['name'] = str(name)
        return t
    if layer == 'label':
        return label_tags(p) if gtype == 'P' else None
    return None


# ---------------------------------------------------------------- ワーカー側
G = {}


def init_worker(tile_dir, zoom, opt):
    G.update(tile_dir=tile_dir, zoom=zoom, opt=opt)


def flatten(geom):
    """GeoJSON 風ジオメトリ -> ('P'|'L'|'A', 部品リスト)"""
    t, c = geom['type'], geom['coordinates']
    if t == 'Point':
        return 'P', [c]
    if t == 'MultiPoint':
        return 'P', list(c)
    if t == 'LineString':
        return 'L', [c]
    if t == 'MultiLineString':
        return 'L', list(c)
    if t == 'Polygon':
        return 'A', [c]
    if t == 'MultiPolygon':
        return 'A', list(c)
    return None, []


def inside(parts, gtype, ext):
    if gtype == 'L':
        rings = parts
    else:
        rings = [r for poly in parts for r in poly]
    for r in rings:
        for x, y in r:
            if x < 0 or y < 0 or x > ext or y > ext:
                return False
    return True


def clip(geom, gtype, ext):
    """タイル境界の外(バッファ部分)を切り落とす"""
    g = shape(geom)
    if gtype == 'A' and not g.is_valid:
        g = make_valid(g)
    g = g.intersection(box(0, 0, ext, ext))
    out = []
    stack = [g]
    while stack:
        h = stack.pop()
        if h.is_empty:
            continue
        gt = h.geom_type
        if gt.startswith('Multi') or gt == 'GeometryCollection':
            stack.extend(h.geoms)
        elif gt == 'LineString' and gtype == 'L':
            out.append(list(h.coords))
        elif gt == 'Polygon' and gtype == 'A':
            out.append([list(h.exterior.coords)] + [list(r.coords) for r in h.interiors])
    return out


def convert_tile(xy):
    """1タイルを読み、(x, y, 点, 線, 面, エラー) を返す。座標は XML 断片にしておく。"""
    tx, ty = xy
    z = G['zoom']
    opt = G['opt']
    path = os.path.join(G['tile_dir'], str(z), str(tx), '%d.pbf' % ty)
    try:
        with open(path, 'rb') as f:
            data = f.read()
        if data[:2] == b'\x1f\x8b':
            data = gzip.decompress(data)
        tile = mapbox_vector_tile.decode(data)
    except Exception as ex:                               # 壊れたタイルは飛ばす
        return tx, ty, [], [], [], '%s: %s' % (path, ex)

    n = float(1 << z)
    pi = math.pi

    def frag(x, yu, ext):
        # ライブラリ既定では y は上向き(タイル下端が0)なので下向きに直してから経緯度へ
        gx = (tx + x / ext) / n
        gy = (ty + (ext - yu) / ext) / n
        lon = gx * 360.0 - 180.0
        lat = math.degrees(math.atan(math.sinh(pi * (1.0 - 2.0 * gy))))
        return ' lat="%.7f" lon="%.7f"' % (lat, lon)

    points, lines, areas = [], [], []
    for lname, layer in tile.items():
        ext = float(layer.get('extent', 4096))
        for feat in layer.get('features', ()):
            geom = feat.get('geometry')
            if not geom or 'type' not in geom:
                continue
            gtype, parts = flatten(geom)
            if gtype is None:
                continue
            tags = tags_for(lname, gtype, feat.get('properties') or {}, opt)
            if not tags:
                continue
            tagxml = ''.join('<tag k=%s v=%s/>' % (quoteattr(k), quoteattr(clean(v)))
                             for k, v in tags.items())
            if gtype == 'P':
                for x, y in parts:
                    if 0 <= x < ext and 0 <= y < ext:     # バッファ内の重複点は捨てる
                        points.append((frag(x, y, ext), tagxml))
                continue
            if not inside(parts, gtype, ext):
                try:
                    parts = clip(geom, gtype, ext)
                except Exception:
                    continue
            if gtype == 'L':
                snap = lname == 'road'
                for ln in parts:
                    if len(ln) < 2:
                        continue
                    if snap:
                        # 道路は交差点・タイル境界でノードを共有させる(ルート検索用)
                        pts = [(frag(x, y, ext), round(x / ext, 6), round((ext - y) / ext, 6))
                               for x, y in ln]
                        lines.append((tagxml, pts, True))
                    else:
                        lines.append((tagxml, [frag(x, y, ext) for x, y in ln], False))
            else:
                for poly in parts:
                    rings = []
                    for r in poly:
                        if len(r) >= 2 and tuple(r[0]) == tuple(r[-1]):
                            r = r[:-1]
                        if len(r) >= 3:
                            rings.append([frag(x, y, ext) for x, y in r])
                        elif not rings:
                            break                         # 外周が不正
                    if rings:
                        areas.append((tagxml, rings))
    return tx, ty, points, lines, areas, None


def clean(v):
    return ''.join(ch for ch in str(v) if ch >= ' ')


# ---------------------------------------------------------------- 親プロセス側
class GzWriter:
    """外部 gzip にパイプして書き出す(圧縮を別プロセスに逃がす)"""

    def __init__(self, path):
        self.out = open(path, 'wb')
        self.proc = subprocess.Popen(['gzip', '-1'], stdin=subprocess.PIPE, stdout=self.out)
        self.buf = []
        self.size = 0

    def write(self, s):
        self.buf.append(s)
        self.size += len(s)
        if self.size > 4 << 20:
            self.flush()

    def flush(self):
        if self.buf:
            self.proc.stdin.write(''.join(self.buf).encode('utf-8'))
            self.buf, self.size = [], 0

    def close(self):
        self.flush()
        self.proc.stdin.close()
        rc = self.proc.wait()
        self.out.close()
        if rc != 0:
            raise RuntimeError('gzip failed')


EDGE_TOL = 2.0 / 4096      # タイル境界上で同一点とみなす許容差(タイル幅に対する比)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--tile-dir', required=True)
    ap.add_argument('--zoom', type=int, required=True)
    ap.add_argument('--list', required=True, help='"x y" を1行ずつ並べたタイル一覧')
    ap.add_argument('--out-dir', required=True)
    ap.add_argument('--jobs', type=int, default=os.cpu_count() or 1)
    ap.add_argument('--buildings', type=int, default=1)
    ap.add_argument('--contours', type=int, default=1)
    a = ap.parse_args()

    tiles = []
    with open(a.list) as f:
        for line in f:
            p = line.split()
            if len(p) == 2:
                x, y = int(p[0]), int(p[1])
                if os.path.isfile(os.path.join(a.tile_dir, str(a.zoom), str(x), '%d.pbf' % y)):
                    tiles.append((x, y))
    tiles.sort(key=lambda t: (t[1], t[0]))                # 行(y)ごとに西から東へ
    if not tiles:
        sys.exit('変換できるタイルがありません')

    os.makedirs(a.out_dir, exist_ok=True)
    wn = GzWriter(os.path.join(a.out_dir, 'nodes.xml.gz'))
    ww = GzWriter(os.path.join(a.out_dir, 'ways.xml.gz'))
    wr = GzWriter(os.path.join(a.out_dir, 'relations.xml.gz'))
    opt = {'buildings': bool(a.buildings), 'contours': bool(a.contours)}

    nid = wid = rid = 0
    edges = {}             # タイル境界 -> [(境界に沿った位置, ノードID)]
    cur_row = None
    bad = []
    done = 0

    def edge_node(key, pos, fr):
        nonlocal nid
        lst = edges.setdefault(key, [])
        for q, i in lst:
            if abs(q - pos) <= EDGE_TOL:
                return i
        nid += 1
        wn.write('<node id="%d" version="1"%s/>\n' % (nid, fr))
        lst.append((pos, nid))
        return nid

    with mp.Pool(a.jobs, init_worker, (a.tile_dir, a.zoom, opt)) as pool:
        for tx, ty, points, lines, areas, err in pool.imap(convert_tile, tiles, chunksize=4):
            done += 1
            if err:
                bad.append(err)
                continue
            if ty != cur_row:                             # 行が変わったら不要な境界情報を捨てる
                cur_row = ty
                edges = {k: v for k, v in edges.items() if k[0] == 'h' and k[1] >= ty}

            for fr, tagxml in points:
                nid += 1
                wn.write('<node id="%d" version="1"%s>%s</node>\n' % (nid, fr, tagxml))

            local = {}
            for tagxml, pts, snap in lines:
                if snap:
                    refs = []
                    for fr, fx, fy in pts:
                        i = local.get((fx, fy))
                        if i is None:
                            if fx <= 0.0:
                                i = edge_node(('v', tx, ty), fy, fr)
                            elif fx >= 1.0:
                                i = edge_node(('v', tx + 1, ty), fy, fr)
                            elif fy <= 0.0:
                                i = edge_node(('h', ty, tx), fx, fr)
                            elif fy >= 1.0:
                                i = edge_node(('h', ty + 1, tx), fx, fr)
                            else:
                                nid += 1
                                i = nid
                                wn.write('<node id="%d" version="1"%s/>\n' % (i, fr))
                            local[(fx, fy)] = i
                        if not refs or refs[-1] != i:
                            refs.append(i)
                    if len(refs) < 2:
                        continue
                else:
                    base = nid
                    wn.write(''.join('<node id="%d" version="1"%s/>\n' % (base + k + 1, fr)
                                     for k, fr in enumerate(pts)))
                    nid += len(pts)
                    refs = range(base + 1, nid + 1)
                wid += 1
                ww.write('<way id="%d" version="1">%s%s</way>\n' % (
                    wid, ''.join('<nd ref="%d"/>' % i for i in refs), tagxml))

            for tagxml, rings in areas:
                members = []
                multi = len(rings) > 1
                for ring in rings:
                    base = nid
                    wn.write(''.join('<node id="%d" version="1"%s/>\n' % (base + k + 1, fr)
                                     for k, fr in enumerate(ring)))
                    nid += len(ring)
                    wid += 1
                    ww.write('<way id="%d" version="1">%s<nd ref="%d"/>%s</way>\n' % (
                        wid, ''.join('<nd ref="%d"/>' % i for i in range(base + 1, nid + 1)),
                        base + 1, '' if multi else tagxml))
                    members.append(wid)
                if multi:                                 # 穴あきポリゴンはマルチポリゴンに
                    rid += 1
                    wr.write('<relation id="%d" version="1">'
                             '<member type="way" ref="%d" role="outer"/>%s'
                             '<tag k="type" v="multipolygon"/>%s</relation>\n' % (
                                 rid, members[0],
                                 ''.join('<member type="way" ref="%d" role="inner"/>' % m
                                         for m in members[1:]), tagxml))

            if done % 500 == 0 or done == len(tiles):
                print('  %d / %d タイル (node %d, way %d, relation %d)'
                      % (done, len(tiles), nid, wid, rid), file=sys.stderr, flush=True)

    wn.close()
    ww.close()
    wr.close()
    if bad:
        with open(os.path.join(a.out_dir, 'bad_tiles.txt'), 'w') as f:
            f.write('\n'.join(bad) + '\n')
        print('  読めなかったタイル: %d 枚 (bad_tiles.txt 参照)' % len(bad), file=sys.stderr)
    if nid == 0:
        sys.exit('地物が1つも変換されませんでした')


if __name__ == '__main__':
    main()
PYEOF

# =============================================================================
# 工程1: 地理院ベクトルタイルのダウンロード
# =============================================================================
plan_tiles() {   # $1 = mokuroku のパス (空なら範囲内を総当たり)
  python3 "$TOOLS_DIR/plan_tiles.py" --bbox "$BBOX" --zoom "$ZOOM" \
    --tile-dir "$TILE_DIR" --base-url "$TILE_BASE_URL" --plan-dir "$PLAN_DIR" \
    --chunk "$DL_CHUNK" ${1:+--mokuroku "$1"}
}

step_download() {
  local mokuroku="" plan total todo pass
  if [[ "$USE_MOKUROKU" == 1 ]]; then
    mokuroku="$WORKDIR/mokuroku.csv.gz"
    if [[ ! -s "$mokuroku" ]]; then
      log "タイル一覧 (mokuroku, 約70MB) を取得中..."
      curl -fSL --retry 3 -o "$mokuroku.tmp" "$TILE_BASE_URL/mokuroku.csv.gz" \
        && mv "$mokuroku.tmp" "$mokuroku" \
        || { warn "mokuroku を取得できません。範囲内の全タイルを総当たりで取得します"; mokuroku=""; }
    fi
  fi

  for pass in 1 2 3; do
    if ! plan="$(plan_tiles "$mokuroku")"; then
      [[ -n "$mokuroku" ]] || die "タイル一覧の作成に失敗しました"
      warn "mokuroku に該当タイルがありません。総当たりに切り替えます"
      mokuroku=""
      plan="$(plan_tiles "")"
    fi
    read -r total todo <<<"$plan"
    log "対象タイル $total 枚 / 未取得 $todo 枚 (ズーム $ZOOM, $pass 回目)"
    [[ "$todo" -gt 0 ]] || break
    # 1つの curl プロセスが DL_CHUNK 枚を1接続で順に取得し、それを DL_JOBS 並列で回す
    find "$PLAN_DIR" -name 'dl-*.cfg' -print0 | sort -z |
      xargs -0 -r -P "$DL_JOBS" -n 1 \
        curl --fail --silent --show-error --location --compressed --create-dirs \
             --retry 5 --retry-delay 3 --connect-timeout 20 --max-time 300 -K \
        2> "$WORKDIR/download-errors.log" || true
    # 総当たりの場合、海上など存在しないタイル(404)は正常なので再試行しない
    [[ -n "$mokuroku" ]] || break
  done

  read -r total todo <<<"$(plan_tiles "$mokuroku")"
  local got=$(( total - todo ))
  log "ダウンロード済み $got 枚"
  [[ "$got" -gt 0 ]] || die "タイルを1枚も取得できませんでした ($WORKDIR/download-errors.log を確認)"
  if [[ -n "$mokuroku" && "$todo" -gt 0 ]]; then
    die "$todo 枚のタイルを取得できませんでした。再実行すると続きから取得します ($WORKDIR/download-errors.log)"
  fi
}

# =============================================================================
# 工程2: OSM 形式へ変換
# =============================================================================
setup_python() {
  if [[ ! -x "$PY" ]]; then
    log "Python 仮想環境を作成中..."
    python3 -m venv "$VENV" || die "venv を作成できません: sudo apt install python3-venv"
  fi
  if ! "$PY" -c 'import mapbox_vector_tile, shapely' 2>/dev/null; then
    log "Python ライブラリ (mapbox-vector-tile, shapely) をインストール中..."
    "$PY" -m pip install --quiet --upgrade pip
    "$PY" -m pip install --quiet 'mapbox-vector-tile>=2.0' 'shapely>=2.0'
  fi
}

step_convert() {
  setup_python
  # download 工程を飛ばした場合は、指定範囲のタイル一覧を作り直す
  has_step download || plan_tiles "" >/dev/null
  log "ベクトルタイルを OSM 形式に変換中 (並列 $JOBS)..."
  rm -rf "$PARTS_DIR"
  "$PY" "$TOOLS_DIR/mvt2osm.py" --tile-dir "$TILE_DIR" --zoom "$ZOOM" \
    --list "$PLAN_DIR/tiles.txt" --out-dir "$PARTS_DIR" --jobs "$JOBS" \
    --buildings "$BUILDINGS" --contours "$CONTOURS"

  log "OSM ファイルを結合中: $OSM_FILE"
  local gz="gzip -1"
  command -v pigz >/dev/null && gz="pigz -1"
  {
    printf '%s\n' "<?xml version='1.0' encoding='UTF-8'?>" \
                  '<osm version="0.6" generator="gsi2garmin">'
    gzip -dc "$PARTS_DIR/nodes.xml.gz" "$PARTS_DIR/ways.xml.gz" "$PARTS_DIR/relations.xml.gz"
    printf '%s\n' '</osm>'
  } | $gz > "$OSM_FILE.tmp"
  mv "$OSM_FILE.tmp" "$OSM_FILE"
  rm -f "$PARTS_DIR"/*.xml.gz
}

# =============================================================================
# 工程3: splitter で分割し、mkgmap で gmapsupp.img を生成
# =============================================================================
fetch_tool() {   # $1=名前(mkgmap|splitter) $2=URL -> jar のパスを出力
  local name="$1" url="$2" dir="$TOOLS_DIR/$1" jar
  jar="$(find "$dir" -name "$name.jar" 2>/dev/null | head -n 1)"
  if [[ -z "$jar" ]]; then
    log "$name をダウンロード中..."
    mkdir -p "$dir"
    curl -fSL --retry 3 -o "$dir/$name.tar.gz" "$url" || die "$name を取得できません: $url"
    tar -xzf "$dir/$name.tar.gz" -C "$dir"
    jar="$(find "$dir" -name "$name.jar" | head -n 1)"
    [[ -n "$jar" ]] || die "$name.jar が見つかりません"
  fi
  printf '%s\n' "$jar"
}

step_build() {
  [[ -s "$OSM_FILE" ]] || die "$OSM_FILE がありません (convert 工程を先に実行してください)"
  [[ -n "$MKGMAP_JAR"   ]] || MKGMAP_JAR="$(fetch_tool mkgmap "$MKGMAP_URL")"
  [[ -n "$SPLITTER_JAR" ]] || SPLITTER_JAR="$(fetch_tool splitter "$SPLITTER_URL")"
  [[ -f "$MKGMAP_JAR" && -f "$SPLITTER_JAR" ]] || die "mkgmap.jar / splitter.jar が見つかりません"

  log "splitter で分割中..."
  rm -rf "$SPLIT_DIR" "$IMG_DIR"
  mkdir -p "$SPLIT_DIR" "$IMG_DIR"
  java "-Xmx$JAVA_XMX" -jar "$SPLITTER_JAR" \
    --output-dir="$SPLIT_DIR" \
    --mapid="$MAP_ID" \
    --max-nodes="$MAX_NODES" \
    --max-threads="$JOBS" \
    --description="$MAP_NAME" \
    "$OSM_FILE" > "$WORKDIR/splitter.log" 2>&1 \
    || { tail -n 30 "$WORKDIR/splitter.log" >&2; die "splitter が失敗しました ($WORKDIR/splitter.log)"; }
  [[ -s "$SPLIT_DIR/template.args" ]] || die "splitter の出力 (template.args) がありません"

  log "mkgmap で IMG を生成中..."
  local opts=(
    --gmapsupp
    --output-dir="$IMG_DIR"
    --family-id="$FAMILY_ID"
    --product-id=1
    --family-name="$MAP_NAME"
    --series-name="$MAP_NAME"
    --area-name="Japan"
    --country-name="JAPAN"
    --country-abbr="JPN"
    --copyright-message="Source: GSI Japan vector tile experiment (experimental_bvmap)"
    --code-page="$CODE_PAGE"
    --max-jobs="$JOBS"
    --keep-going
  )
  [[ "$ROUTE" == 1 ]] && opts+=(--route)
  # template.args 内の入力ファイルは相対パスなので split ディレクトリで実行する
  ( cd "$SPLIT_DIR" && java "-Xmx$JAVA_XMX" -jar "$MKGMAP_JAR" "${opts[@]}" -c template.args ) \
    > "$WORKDIR/mkgmap.log" 2>&1 \
    || { tail -n 30 "$WORKDIR/mkgmap.log" >&2; die "mkgmap が失敗しました ($WORKDIR/mkgmap.log)"; }

  [[ -s "$IMG_DIR/gmapsupp.img" ]] || die "gmapsupp.img が生成されませんでした ($WORKDIR/mkgmap.log)"
  cp -f "$IMG_DIR/gmapsupp.img" "$OUTDIR/gmapsupp.img"
  log "完成: $OUTDIR/gmapsupp.img ($(du -h "$OUTDIR/gmapsupp.img" | cut -f1))"
  log "Garmin 本体または microSD の /Garmin/ フォルダにコピーしてください"
}

# ----------------------------- 実行 ------------------------------------------
log "範囲 $BBOX / ズーム $ZOOM / 作業 $WORKDIR / 工程 $STEPS"
has_step download && step_download
has_step convert  && step_convert
has_step build    && step_build
log "終了"
