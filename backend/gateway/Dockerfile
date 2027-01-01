FROM python:3.12-slim

WORKDIR /app

RUN apt-get update && apt-get install -y --no-install-recommends \
    libwebp-dev \
    && rm -rf /var/lib/apt/lists/*

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY app ./app
RUN mkdir -p /data/db /data/cache /app/models_onnx

ENV GATEWAY_HOST=0.0.0.0
ENV GATEWAY_PORT=8000
ENV SQLITE_DB_PATH=/data/db/aggregator.db
ENV IMAGE_CACHE_DIR=/data/cache
ENV BOORU_BRIDGE_URL=http://booru-bridge:3100

EXPOSE 8000

CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
