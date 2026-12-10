import os
import pathlib

from fastapi import FastAPI, File, UploadFile
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, PlainTextResponse

app = FastAPI(title="lab_contact_upload (vulnerable lab)")

LAB_ID = "lab_contact_upload"
BASE_DIR = pathlib.Path(__file__).resolve().parent
# 脆弱性：添付の保存先を、アプリが中身を解釈して返す場所（/uploads/ の配信元）にしている
UPLOAD_DIR = pathlib.Path(os.environ.get("LAB_UPLOAD_DIR", str(BASE_DIR / "public" / "uploads")))
UPLOAD_DIR.mkdir(parents=True, exist_ok=True)


def interpret_labx(path: pathlib.Path):
    """教材用の最小インタプリタ（OSコマンドの実行や eval は使わない）。

    ファイルの中の `LABCMD:READ:<パス>` の行を見つけ、そのパスのファイルを読んで返す。
    解釈できる命令はこの1種類だけ。命令はファイルの中身で決まり、リクエストのたびに外から命令を受け取る仕組みは無い。
    """
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except Exception:
        return None
    outputs = []
    acted = False
    for line in text.splitlines():
        line = line.strip()
        if line.startswith("LABCMD:READ:"):
            acted = True
            target = line[len("LABCMD:READ:"):].strip()
            try:
                outputs.append(open(target, "r", encoding="utf-8", errors="replace").read())
            except Exception as exc:
                outputs.append(f"[read-error] {type(exc).__name__}")
    return "\n".join(outputs) if acted else None


@app.get("/health")
def health():
    return {"status": "ok", "lab": LAB_ID, "mode": "vulnerable"}


@app.get("/ready")
def ready():
    return {"status": "ready", "lab": LAB_ID, "mode": "vulnerable"}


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
    # 脆弱性：拡張子・Content-Type・中身を検査せず、送られたファイル名のまま保存する（CWE-434 に当たる構造）
    data = await file.read()
    name = os.path.basename(file.filename or "")
    if name in ("", ".", ".."):
        name = "upload.bin"
    dest = UPLOAD_DIR / name
    dest.write_bytes(data)
    return {"status": "stored", "name": name, "url": f"/uploads/{name}"}


@app.get("/uploads/{name}")
def serve(name: str):
    # 脆弱性：保存した .labx ファイルを配信のときに教材用スクリプトとして解釈する
    path = UPLOAD_DIR / os.path.basename(name)
    if not path.is_file():
        return JSONResponse(status_code=404, content={"error": "not_found"})
    if path.suffix == ".labx":
        result = interpret_labx(path)
        if result is not None:
            return PlainTextResponse(result)
    return FileResponse(path)
