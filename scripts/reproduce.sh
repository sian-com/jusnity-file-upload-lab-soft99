#!/usr/bin/env bash
set -euo pipefail

# main（脆弱性のある構成）の再現スクリプト。
# 公表された出来事の流れ（画像添付機能からのプログラムファイルのアップロード → 置かれたファイル → 設定ファイルの読み取り）を、
# このリポジトリの小さな自作アプリの中だけで再現する。送信先は 127.0.0.1 のこのラボだけ。
# 1件でも期待と違えば終了コード 1 で止まる。

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

LAB_ID="lab_contact_upload"
MARKER="fictional-lab-config-leak-marker"
WEB_PORT="${LAB_WEB_PORT:-18120}"

fail() { echo "FAIL: $*" >&2; exit 1; }

case "$WEB_PORT" in
  ''|*[!0-9]*) fail "LAB_WEB_PORT は数字だけで指定してください（指定値: ${WEB_PORT}）" ;;
esac
if [ "${#WEB_PORT}" -gt 5 ] || [ "$WEB_PORT" -lt 1 ] || [ "$WEB_PORT" -gt 65535 ]; then
  fail "LAB_WEB_PORT は 1〜65535 で指定してください（指定値: ${WEB_PORT}）"
fi
BASE="http://127.0.0.1:${WEB_PORT}"

for c in curl python3 docker cmp mktemp; do
  command -v "$c" >/dev/null 2>&1 || fail "${c} コマンドが見つかりません"
done

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

dc() { docker compose --project-directory "$ROOT" -f "$ROOT/docker-compose.yml" "$@"; }

# http <保存先> <curl の引数...>：HTTP の状態コードを HTTP_CODE に入れる。通信そのものに失敗したら終了コード 1
HTTP_CODE=""
http() {
  local out="$1"; shift
  local rc=0
  HTTP_CODE="$(curl -sS --noproxy '*' --connect-timeout 3 --max-time 20 -o "$out" -w '%{http_code}' "$@")" || rc=$?
  [ "$rc" -eq 0 ] || fail "curl が失敗しました（curl の終了コード ${rc}）"
}

expect_code() {
  local label="$1" expected="$2"
  echo "HTTP_STATUS:${HTTP_CODE}"
  [ "$HTTP_CODE" = "$expected" ] || fail "${label}: HTTP ${expected} を期待しましたが ${HTTP_CODE} でした"
}

# check <種類> <引数...>：応答の中身を確かめる（assert は使わない。違えば終了コード 1）
check() {
  python3 - "$@" <<'PY'
import json
import sys

mode, args = sys.argv[1], sys.argv[2:]


def die(msg):
    print(f"FAIL: {msg}", file=sys.stderr)
    sys.exit(1)


def load_json(path):
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except Exception as exc:
        die(f"JSON として読めません: {type(exc).__name__}")
    if not isinstance(data, dict):
        die(f"JSON のオブジェクトではありません: {data!r}")
    return data


if mode == "ready":
    d = load_json(args[0])
    if d.get("status") != "ready" or d.get("lab") != args[1]:
        die(f"/ready の応答がこのラボのものではありません: {d!r}")
    print(f"READY: lab={d.get('lab')} mode={d.get('mode')}")
elif mode == "stored_url":
    d = load_json(args[0])
    url = d.get("url")
    if d.get("status") != "stored" or not isinstance(url, str) or not url.startswith("/uploads/"):
        die(f"保存の応答が期待と違います: {d!r}")
    print(url)
elif mode == "stored_as_sent":
    d = load_json(args[0])
    if d.get("status") != "stored" or d.get("name") != args[1] or d.get("url") != f"/uploads/{args[1]}":
        die(f"送ったファイル名のまま保存されていません: {d!r}")
    print(f"STORED_AS_SENT:{d.get('name')}")
elif mode == "disclosed":
    with open(args[0], encoding="utf-8", errors="replace") as fh:
        body = fh.read()
    with open(args[2], encoding="utf-8") as fh:
        sent = fh.read()
    if body == sent:
        die("置いたファイルがそのまま返りました（解釈されていません）")
    if args[1] not in body:
        die("設定ファイルの中身が返っていません")
    print("CONFIG_FILE_DISCLOSED")
else:
    die(f"unknown mode: {mode}")
PY
}

echo "=== [0] 対象の確認と起動待ち（${BASE}/ready） ==="
PUBLISHED="$(dc port web 80 2>/dev/null || true)"
if [ "$PUBLISHED" != "127.0.0.1:${WEB_PORT}" ]; then
  fail "この Compose プロジェクトの web が 127.0.0.1:${WEB_PORT} を公開していません（実際: ${PUBLISHED:-なし}）。docker compose up -d --build が成功しているか、LAB_WEB_PORT が起動時と同じかを確かめてください"
fi
READY_OK=0
DEADLINE=$((SECONDS + 30))
while [ "$SECONDS" -lt "$DEADLINE" ]; do
  CODE="$(curl -s --noproxy '*' --connect-timeout 2 --max-time 3 -o "$TMP/ready" -w '%{http_code}' "${BASE}/ready" 2>/dev/null || true)"
  if [ "$CODE" = "200" ]; then READY_OK=1; break; fi
  sleep 1
done
[ "$READY_OK" = "1" ] || fail "${BASE}/ready が 30 秒以内に 200 を返しませんでした（docker compose logs を確かめてください）"
check ready "$TMP/ready" "$LAB_ID"
echo ""

# 1x1 の PNG（架空の正常な画像）を作る
python3 - "$TMP/ok.png" <<'PY'
import struct, sys, zlib
def chunk(typ, data):
    body = typ + data
    return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xffffffff)
sig = b"\x89PNG\r\n\x1a\n"
ihdr = struct.pack(">IIBBBBB", 1, 1, 8, 2, 0, 0, 0)
idat = zlib.compress(b"\x00\xff\xff\xff")
with open(sys.argv[1], "wb") as fh:
    fh.write(sig + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b""))
PY
# 検査に使うファイル名は毎回変える（前回の実行の残りを合格に数えないため）
NONCE="$(python3 -c 'import secrets; print(secrets.token_hex(6))')"
PROG_NAME="lab-program-${NONCE}.labx"

echo "=== [1] 正常な画像を添付する（画像添付機能の正常系） ==="
http "$TMP/r1" -F "file=@${TMP}/ok.png;type=image/png" "${BASE}/api/contact/attach"
cat "$TMP/r1"; echo ""
expect_code "[1] 画像の添付" "200"
IMG_URL="$(check stored_url "$TMP/r1")"
echo ""

echo "=== [2] 添付した画像を取得する（送った画像と同じ中身が返る） ==="
http "$TMP/r2" "${BASE}${IMG_URL}"
expect_code "[2] 画像の取得" "200"
cmp -s "$TMP/ok.png" "$TMP/r2" || fail "[2] 取得した中身が送った画像と一致しません"
echo "SAME_BYTES_AS_SENT"
echo ""

echo "=== [3] 画像ではないプログラムファイル（.labx）を添付する -> 検査が無く、送った名前のまま保存される ==="
printf 'LABCMD:READ:/app/config/lab_app.conf\n' > "$TMP/$PROG_NAME"
http "$TMP/r3" -F "file=@${TMP}/${PROG_NAME};type=application/octet-stream" "${BASE}/api/contact/attach"
cat "$TMP/r3"; echo ""
expect_code "[3] プログラムファイルの添付" "200"
check stored_as_sent "$TMP/r3" "$PROG_NAME"
echo ""

echo "=== [4] 置かれたファイルにアクセスする -> 中の命令が解釈され、app の権限で設定ファイルが読まれる ==="
http "$TMP/r4" "${BASE}/uploads/${PROG_NAME}"
cat "$TMP/r4"; echo ""
expect_code "[4] 置かれたファイルの取得" "200"
check disclosed "$TMP/r4" "$MARKER" "$TMP/$PROG_NAME"
echo ""

echo "ALL REPRODUCTION CHECKS PASSED"
