import os
import pathlib
import secrets

from fastapi import FastAPI, File, HTTPException, UploadFile
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse

app = FastAPI(title="lab_contact_upload (fixed lab)")

LAB_ID = "lab_contact_upload"
# 修正（保存・配信層）：添付の保存先を、アプリのコードと設定がある /app の外に置く
UPLOAD_DIR = pathlib.Path(os.environ.get("LAB_UPLOAD_DIR", "/var/lab/uploads"))
UPLOAD_DIR.mkdir(parents=True, exist_ok=True)

# 受け付ける画像の形式。形式ごとに拡張子と Content-Type を1組で持つ。
# 拡張子・Content-Type・中身の先頭（シグネチャ）の3つが同じ形式を指すときだけ受理する。
IMAGE_FORMATS = {
    "png": ({".png"}, "image/png"),
    "jpeg": ({".jpg", ".jpeg"}, "image/jpeg"),
    "gif": ({".gif"}, "image/gif"),
    "webp": ({".webp"}, "image/webp"),
}
MAX_BYTES = 5 * 1024 * 1024


def detect_format(head: bytes):
    """中身の先頭のシグネチャから形式を返す（簡易検査。画像として正しく開けることまでは確かめない）。"""
    if head.startswith(b"\x89PNG\r\n\x1a\n"):
        return "png"
    if head.startswith(b"\xff\xd8\xff"):
        return "jpeg"
    if head.startswith((b"GIF87a", b"GIF89a")):
        return "gif"
    if head[:4] == b"RIFF" and head[8:12] == b"WEBP":
        return "webp"
    return None


@app.get("/health")
def health():
    return {"status": "ok", "lab": LAB_ID, "mode": "fixed"}


@app.get("/ready")
def ready():
    return {"status": "ready", "lab": LAB_ID, "mode": "fixed"}


@app.get("/", response_class=HTMLResponse)
def index():
    return (
        "<h1>lab_contact_upload</h1>"
        "<p>fictional contact form with image attachment (local teaching lab).</p>"
        "<form method=\"post\" action=\"/api/contact/attach\" enctype=\"multipart/form-data\">"
        "<input type=\"file\" name=\"file\"><button type=\"submit\">attach</button></form>"
    )


@app.post("/api/contact/attach")
async def attach(file: UploadFile = File(...)):
    # 修正（アップロード層）：拡張子・Content-Type・中身のシグネチャを検証し、画像以外を拒否する
    data = await file.read(MAX_BYTES + 1)
    ext = pathlib.Path(file.filename or "").suffix.lower()
    content_type = (file.content_type or "").split(";")[0].strip().lower()
    fmt = detect_format(data[:16])
    if (
        len(data) > MAX_BYTES
        or fmt is None  # 空のファイルや、画像のシグネチャで始まらない中身
        or ext not in IMAGE_FORMATS[fmt][0]
        or content_type != IMAGE_FORMATS[fmt][1]
    ):
        raise HTTPException(status_code=422, detail="画像ファイル（png/jpeg/gif/webp）だけを添付できます")
    # 保存名はアプリが作る（送られたファイル名は使わない。拡張子も判定した形式から決める）
    safe_name = f"{secrets.token_hex(16)}.{fmt}"
    (UPLOAD_DIR / safe_name).write_bytes(data)
    return {"status": "stored", "name": safe_name, "url": f"/uploads/{safe_name}"}


@app.get("/uploads/{name}")
def serve(name: str):
    # 修正（保存・配信層）：保存したファイルを解釈せず、常に添付（ダウンロード）としてそのまま返す
    path = UPLOAD_DIR / os.path.basename(name)
    if not path.is_file():
        return JSONResponse(status_code=404, content={"error": "not_found"})
    return FileResponse(
        path,
        media_type="application/octet-stream",
        filename=path.name,
        headers={"X-Content-Type-Options": "nosniff"},
    )
