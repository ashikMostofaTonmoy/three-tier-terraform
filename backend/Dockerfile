# Backend image: Node.js + only the production dependencies + our source.
# Build from the repo root:  docker build -t three-tier-backend backend/
# Full name (docker.io/library/...): Docker guesses the registry for short
# names, Podman refuses to (lesson 22 §7.4). The full name works in both.
FROM docker.io/library/node:24-alpine

WORKDIR /app
ENV NODE_ENV=production

# Dependencies first, source second: Docker caches each layer, so editing
# src/ re-runs only the COPY below — not `npm ci` (see lesson 17 §7).
COPY package.json package-lock.json ./
RUN npm ci --omit=dev && npm cache clean --force

COPY src ./src

# The official node image ships an unprivileged "node" user. Never run the
# app as root inside the container.
USER node

EXPOSE 3000
# Docker itself checks this; `docker ps` shows (healthy)/(unhealthy).
# wget is part of Alpine's busybox — no curl needed. During the first 10 s
# (start period) it checks every second, so a fresh container is marked
# healthy ~1 s after it's ready instead of after the first 10 s interval.
HEALTHCHECK --interval=10s --timeout=3s --start-period=10s --start-interval=1s --retries=3 \
  CMD wget -qO- http://127.0.0.1:3000/health || exit 1

# exec form (JSON array): node runs as PID 1 and receives SIGTERM directly.
CMD ["node", "src/server.js"]
