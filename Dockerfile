FROM debian:bookworm-slim
ARG GODOT_VERSION=4.8-stable
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates wget unzip libfontconfig1 python3 python3-psycopg2 \
 && rm -rf /var/lib/apt/lists/* \
 && wget -q "https://github.com/godotengine/godot/releases/download/${GODOT_VERSION}/Godot_v${GODOT_VERSION}_linux.x86_64.zip" -O /tmp/godot.zip \
 && unzip -q /tmp/godot.zip -d /opt \
 && mv "/opt/Godot_v${GODOT_VERSION}_linux.x86_64" /usr/local/bin/godot \
 && rm /tmp/godot.zip
WORKDIR /app
COPY project.godot ./
COPY scripts ./scripts
COPY server ./server
COPY profile_db.py ./
COPY start.sh ./
ENV PORT=10000
EXPOSE 10000
CMD ["sh", "/app/start.sh"]
