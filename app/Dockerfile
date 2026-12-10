FROM python:3.12-slim

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt \
    && useradd --no-create-home --uid 10001 --shell /usr/sbin/nologin appuser

COPY . .
# 修正（権限層）：
#  - /app（コードと設定の置き場所）は root 所有のままにし、app の権限では書き換えられないようにする
#  - 設定ファイルは root 所有・600 にして、app の権限（appuser）では読めないようにする
#  - 添付の保存先は /app の外に作り、app の権限で書けるようにする
#    （app の権限では /app の中には書けない。/tmp など OS の既定でだれでも書ける場所には書ける）
#  - app は非root（appuser）で動かす
RUN chown -R root:root /app \
    && chmod -R u=rwX,go=rX /app \
    && chmod 600 /app/config/lab_app.conf \
    && mkdir -p /var/lab/uploads \
    && chown appuser:appuser /var/lab/uploads \
    && chmod 700 /var/lab/uploads

ENV PYTHONDONTWRITEBYTECODE=1
USER appuser
CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8000"]
