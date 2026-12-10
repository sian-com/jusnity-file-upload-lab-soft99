FROM python:3.12-slim

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY . .
# 脆弱性：設定ファイルをだれでも読めるモード（644）のままにし、app も root 権限のまま動かしている
RUN chmod 644 /app/config/lab_app.conf
CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8000"]
