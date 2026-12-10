#!/usr/bin/env bash
set -euo pipefail

# solution（修正済みの構成）の検証スクリプト。3層の修正を別々に確かめる。
# どれか1つの修正を戻すと、その層の検査が終了コード 1 で落ちる。
# 送信先は 127.0.0.1 のこのラボだけ。1件でも期待と違えば終了コード 1 で止まる。

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

LAB_ID="lab_contact_upload"
MARKER="fictional-lab-config-leak-marker"
CONFIG_PATH="/app/config/lab_app.conf"
APP_DIR="/app"
MAX_BYTES=$((5 * 1024 * 1024))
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

dc() { docker compose --project-directory "$ROOT" -f "$ROOT/docker-compose.yml" "$@"; }

TMP="$(mktemp -d)"
# 検査に使う目印は毎回変える（前回の実行の残りを合格に数えないため）
NONCE="$(python3 -c 'import secrets; print(secrets.token_hex(6))')"
TOKEN="lab-token-$(python3 -c 'import secrets; print(secrets.token_hex(12))')"
PROBE_NAME="lab-probe-${NONCE}.labx"
TOKEN_FILE="/tmp/lab-token-${NONCE}.txt"
STORE_DIR=""
cleanup() {
  rm -rf "$TMP"
  # 検査のためにコンテナの中へ置いたファイルを消す（失敗しても検査の結果は変えない）
  if [ -n "$STORE_DIR" ]; then
    dc exec -T app rm -f "${STORE_DIR}/${PROBE_NAME}" "$TOKEN_FILE" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

# http <保存先> <curl の引数...>：HTTP の状態コードを HTTP_CODE に入れる。通信そのものに失敗したら終了コード 1
HTTP_CODE=""
http() {
  local out="$1"; shift
  local rc=0
  HTTP_CODE="$(curl -sS --noproxy '*' --connect-timeout 3 --max-time 30 -o "$out" -w '%{http_code}' "$@")" || rc=$?
  [ "$rc" -eq 0 ] || fail "curl が失敗しました（curl の終了コード ${rc}）"
}

expect_code() {
  local label="$1" expected="$2"
  echo "${label} -> HTTP_STATUS:${HTTP_CODE}"
  [ "$HTTP_CODE" = "$expected" ] || fail "${label}: HTTP ${expected} を期待しましたが ${HTTP_CODE} でした"
}

# upload <ファイル> <送るファイル名> <Content-Type>：添付の API へ送る
upload() {
  http "$TMP/resp" -F "file=@${1};filename=${2};type=${3}" "${BASE}/api/contact/attach"
}

# check <種類> <引数...>：応答の中身を確かめる（assert は使わない。違えば終了コード 1）
check() {
  python3 - "$@" <<'PY'
import json
import re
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
elif mode == "generated_name":
    # 保存名がアプリの作った名前（32桁の16進数＋判定した形式の拡張子）で、送った名前を使っていないこと
    d = load_json(args[0])
    name, sent, ext = d.get("name"), args[1], args[2]
    if d.get("status") != "stored" or not isinstance(name, str):
        die(f"保存の応答が期待と違います: {d!r}")
    if not re.fullmatch(r"[0-9a-f]{32}\." + re.escape(ext), name):
        die(f"保存名がアプリの作った名前の形ではありません: {name!r}")
    if name == sent or d.get("url") != f"/uploads/{name}":
        die(f"保存名か URL が期待と違います: {d!r}")
    print(name)
elif mode == "headers":
    # 解釈もブラウザでの表示もさせない返し方（添付・octet-stream・nosniff）になっていること
    heads = {}
    with open(args[0], encoding="iso-8859-1") as fh:
        for line in fh:
            if ":" in line:
                k, v = line.split(":", 1)
                heads[k.strip().lower()] = v.strip()
    ctype = heads.get("content-type", "").split(";")[0].strip().lower()
    if ctype != "application/octet-stream":
        die(f"Content-Type が application/octet-stream ではありません: {heads.get('content-type')!r}")
    if not heads.get("content-disposition", "").lower().startswith("attachment"):
        die(f"Content-Disposition が attachment ではありません: {heads.get('content-disposition')!r}")
    if heads.get("x-content-type-options", "").lower() != "nosniff":
        die(f"X-Content-Type-Options が nosniff ではありません: {heads.get('x-content-type-options')!r}")
    print("SERVED_AS_ATTACHMENT: application/octet-stream / attachment / nosniff")
elif mode == "no_token":
    with open(args[0], "rb") as fh:
        body = fh.read()
    if args[1].encode() in body:
        die("置いたファイルの命令が解釈されました（読ませた目印が応答に入っています）")
    print("TOKEN_NOT_IN_RESPONSE")
else:
    die(f"unknown mode: {mode}")
PY
}

echo "=== [0] 対象の確認と起動待ち（${BASE}/ready） ==="
PUBLISHED="$(dc port web 80 2>/dev/null || true)"
if [ "$PUBLISHED" != "127.0.0.1:${WEB_PORT}" ]; then
  fail "この Compose プロジェクトの web が 127.0.0.1:${WEB_PORT} を公開していません（実際: ${PUBLISHED:-なし}）。docker compose up -d --build が成功しているか、LAB_WEB_PORT が起動時と同じか、main 側のプロジェクトが同じポートで動いたままになっていないかを確かめてください"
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

# 検査に使うファイルを作る（1x1 の PNG、プログラムファイル、上限ちょうど・上限超過・入口の上限超過の大きさのファイル）
python3 - "$TMP" "$MAX_BYTES" "$TOKEN_FILE" <<'PY'
import pathlib, struct, sys, zlib
tmp, max_bytes, token_file = pathlib.Path(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
def chunk(typ, data):
    body = typ + data
    return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xffffffff)
sig = b"\x89PNG\r\n\x1a\n"
png = sig + chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(b"\x00\xff\xff\xff")) + chunk(b"IEND", b"")
(tmp / "ok.png").write_bytes(png)
(tmp / "program.txt").write_bytes(b"LABCMD:READ:/app/config/lab_app.conf\n")
(tmp / "probe.labx").write_bytes(f"LABCMD:READ:{token_file}\n".encode())
(tmp / "empty.bin").write_bytes(b"")
(tmp / "max.bin").write_bytes(png + b"\x00" * (max_bytes - len(png)))
(tmp / "over.bin").write_bytes(png + b"\x00" * (max_bytes - len(png) + 1))
(tmp / "huge.bin").write_bytes(png + b"\x00" * (7 * 1024 * 1024 - len(png)))
PY

count_stored() {
  # 保存先のファイル数（拒否した添付が保存されていないことを確かめるために使う）
  dc exec -T app sh -c 'ls -1A "$1" | wc -l' sh "$1" | tr -d '[:space:]'
}

echo "=== [1] アップロード層：正常な画像は受理され、アプリが作った名前で保存され、同じ中身を取得できる ==="
upload "$TMP/ok.png" "ok.png" "image/png"
cat "$TMP/resp"; echo ""
expect_code "[1] 画像の添付" "200"
IMG_NAME="$(check generated_name "$TMP/resp" "ok.png" "png")"
http "$TMP/img" -D "$TMP/img.headers" "${BASE}/uploads/${IMG_NAME}"
expect_code "[1] 画像の取得" "200"
cmp -s "$TMP/ok.png" "$TMP/img" || fail "[1] 取得した中身が送った画像と一致しません"
echo "SAME_BYTES_AS_SENT"
# 画像も含めて常に添付（octet-stream・attachment・nosniff）で返ること（画像なら image/png で返ってしまう、という戻しを見逃さない）
check headers "$TMP/img.headers"
upload "$TMP/max.bin" "max.png" "image/png"
expect_code "[1] 上限ちょうど（${MAX_BYTES} バイト）の画像の添付" "200"
echo ""

echo "=== [1b] 保存先の場所を確かめる（[2] と [3] で使う） ==="
FOUND="$(dc exec -T app find / -xdev -type f -name "$IMG_NAME" -not -path '/proc/*' 2>/dev/null || true)"
[ -n "$FOUND" ] || fail "保存した画像がコンテナの中に見つかりません"
[ "$(printf '%s\n' "$FOUND" | wc -l | tr -d '[:space:]')" = "1" ] || fail "保存した画像が複数の場所にあります: ${FOUND}"
STORE_DIR="$(dirname "$FOUND")"
echo "STORE_DIR:${STORE_DIR}"
BEFORE="$(count_stored "$STORE_DIR")"
case "$BEFORE" in ''|*[!0-9]*) fail "保存先のファイル数を数えられません" ;; esac
echo ""

echo "=== [2] アップロード層：画像ではないもの・条件が1つでも合わないものは拒否され、保存されない ==="
reject() {
  local label="$1"; shift
  upload "$@"
  expect_code "[2] ${label}" "422"
}
reject "プログラムファイル（.labx・octet-stream・中身は命令）" "$TMP/program.txt" "lab-program-${NONCE}.labx" "application/octet-stream"
reject "拡張子だけが違う（中身と Content-Type は PNG）" "$TMP/ok.png" "ok-${NONCE}.labx" "image/png"
reject "Content-Type だけが違う（拡張子と中身は PNG）" "$TMP/ok.png" "ok-${NONCE}.png" "application/octet-stream"
reject "中身だけが違う（拡張子と Content-Type は PNG）" "$TMP/program.txt" "fake-${NONCE}.png" "image/png"
reject "形式の食い違い（中身は PNG、拡張子と Content-Type は GIF）" "$TMP/ok.png" "ok-${NONCE}.gif" "image/gif"
reject "二重の拡張子（.png.labx）" "$TMP/ok.png" "ok-${NONCE}.png.labx" "image/png"
reject "大文字の拡張子（.LABX）" "$TMP/program.txt" "lab-program-${NONCE}.LABX" "application/octet-stream"
reject "空のファイル" "$TMP/empty.bin" "empty-${NONCE}.png" "image/png"
reject "上限超過（$((MAX_BYTES + 1)) バイト）" "$TMP/over.bin" "over-${NONCE}.png" "image/png"
upload "$TMP/huge.bin" "huge-${NONCE}.png" "image/png"
expect_code "[2] 入口（Nginx）の上限 6MB を超える送信（7MB）" "413"
AFTER="$(count_stored "$STORE_DIR")"
echo "STORED_FILES: before=${BEFORE} after=${AFTER}"
[ "$BEFORE" = "$AFTER" ] || fail "[2] 拒否したはずの添付が保存されています"
echo ""

echo "=== [3] 保存・配信層：保存先は ${APP_DIR} の外にあり、置かれた .labx は解釈されずそのまま返る ==="
case "$STORE_DIR" in
  "$APP_DIR"|"$APP_DIR"/*) fail "[3] 保存先が ${APP_DIR} の中にあります: ${STORE_DIR}" ;;
esac
echo "STORE_DIR_OUTSIDE_APP_DIR"
# 正の対照：命令が読ませようとする目印のファイルを app の権限で読める状態にして置く（読めないから返らない、という偽の合格を防ぐ）
dc exec -T app sh -c 'umask 022 && printf "%s\n" "$1" > "$2"' sh "$TOKEN" "$TOKEN_FILE" || fail "[3] 目印のファイルを置けません"
[ "$(dc exec -T app cat "$TOKEN_FILE" | tr -d '\r\n')" = "$TOKEN" ] || fail "[3] 目印のファイルを app の権限で読めません"
# 添付の API は .labx を拒否するので、検査のためにコンテナの中から保存先へ直接置く
dc exec -T app sh -c 'umask 022 && cat > "$1"' sh "${STORE_DIR}/${PROBE_NAME}" < "$TMP/probe.labx" || fail "[3] 検査用の .labx を保存先に置けません"
http "$TMP/probe.out" -D "$TMP/probe.headers" "${BASE}/uploads/${PROBE_NAME}"
expect_code "[3] 置かれた .labx の取得" "200"
check no_token "$TMP/probe.out" "$TOKEN"
cmp -s "$TMP/probe.labx" "$TMP/probe.out" || fail "[3] 置いたファイルと違う中身が返りました"
echo "SAME_BYTES_AS_PLACED"
check headers "$TMP/probe.headers"
echo ""

echo "=== [4] 権限層：app は非root で動き、設定ファイルを読むことも ${APP_DIR} を書き換えることもできない ==="
# 正の対照：設定ファイルがあり、root なら目印を読めること（ファイルが無いから読めない、という偽の合格を防ぐ）
dc exec -T -u 0 app python3 - "$CONFIG_PATH" "$MARKER" <<'PY' || fail "[4] 正の対照（root で設定ファイルを読む）が期待と違います"
import os, stat, sys
path, marker = sys.argv[1], sys.argv[2]
st = os.stat(path)
with open(path, encoding="utf-8") as fh:
    has_marker = marker in fh.read()
mode = stat.S_IMODE(st.st_mode)
print(f"ROOT_CONTROL: owner_uid={st.st_uid} mode={mode:o} marker_present={has_marker}")
if st.st_uid != 0 or mode != 0o600 or not has_marker:
    sys.exit(1)
PY
dc exec -T app python3 - "$CONFIG_PATH" "$APP_DIR" <<'PY' || fail "[4] app の権限の検査が期待と違います"
import json, os, sys
path, app_dir = sys.argv[1], sys.argv[2]
res = {"uid": os.getuid(), "euid": os.geteuid()}
# サーバーのプロセス（PID 1）の実効 UID
with open("/proc/1/status", encoding="utf-8") as fh:
    for line in fh:
        if line.startswith("Uid:"):
            res["server_euid"] = int(line.split()[2])


def attempt(label, fn):
    try:
        fn()
        res[label] = "ALLOWED"
    except PermissionError:
        res[label] = "PermissionError"
    except Exception as exc:
        res[label] = f"OTHER:{type(exc).__name__}"


def read_config():
    with open(path, encoding="utf-8") as fh:
        fh.read()


def write_new(target):
    def run():
        with open(target, "x", encoding="utf-8") as fh:
            fh.write("x")
        os.remove(target)
    return run


def replace_config():
    moved = path + ".lab-moved"
    os.rename(path, moved)
    os.rename(moved, path)  # 動かせてしまったときは元に戻す（結果は ALLOWED になり、検査は落ちる）


attempt("read_config", read_config)
attempt("replace_config", replace_config)
attempt("write_config_dir", write_new(os.path.join(os.path.dirname(path), "lab-write-test")))
attempt("write_app_dir", write_new(os.path.join(app_dir, "lab-write-test")))
print(json.dumps(res, ensure_ascii=False))
ok = (
    res["uid"] != 0
    and res["euid"] != 0
    and res.get("server_euid") not in (0, None)
    and all(res[k] == "PermissionError" for k in ("read_config", "replace_config", "write_config_dir", "write_app_dir"))
)
sys.exit(0 if ok else 1)
PY
echo "APP_IS_NON_ROOT_AND_CANNOT_READ_OR_REPLACE_CONFIG"
echo ""

echo "ALL FIXED VERIFICATION CHECKS PASSED"
