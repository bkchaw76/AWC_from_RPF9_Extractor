FROM debian:bookworm-slim
ENV DEBIAN_FRONTEND=noninteractive PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
ENV APPDATA=/cache GAME_DIR=/game TZ=Asia/Singapore
RUN apt-get update && apt-get install -y --no-install-recommends \
    python3 python3-venv python3-tk ffmpeg ca-certificates tzdata \
    && rm -rf /var/lib/apt/lists/*
RUN python3 -m venv --system-site-packages /opt/venv
RUN /opt/venv/bin/pip install --no-cache-dir "fastapi>=0.115,<1" "uvicorn>=0.30,<1" "pillow>=10,<13" "opencc-python-reimplemented==0.1.7"
ENV PATH="/opt/venv/bin:$PATH"
WORKDIR /app
COPY extractor /app/extractor
COPY radio /app/radio
COPY web /app/web
RUN mkdir -p /cache /game
ADD https://raw.githubusercontent.com/bkchaw76/AWC_from_RPF9_Extractor/main/icon.jpg /tmp/vi-icon.jpg
RUN python -c 'from PIL import Image,ImageOps; import base64,io; im=Image.open("/tmp/vi-icon.jpg").convert("RGB"); b=io.BytesIO(); ImageOps.fit(im,(512,512)).save(b,"PNG"); open("/app/web/static/icon.svg","w").write("<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 512 512\"><image width=\"512\" height=\"512\" href=\"data:image/png;base64,"+base64.b64encode(b.getvalue()).decode()+"\"/></svg>")'
EXPOSE 8088
CMD ["uvicorn","web.app:app","--host","0.0.0.0","--port","8088"]
