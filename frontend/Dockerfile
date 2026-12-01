# Frontend image, multi-stage (lesson 17 §8):
#   stage 1 "build": Node + all dev dependencies → `vite build` → static files
#   stage 2: plain Nginx + ONLY those static files. Node, node_modules and
#            the source never reach the final image.
# Build:  docker build -t three-tier-frontend --build-arg BUILD_ID=$(git rev-parse --short HEAD) frontend/

# Full image names (docker.io/...): Docker guesses the registry for short
# names, Podman refuses to (lesson 22 §7.4). Full names work in both.
FROM docker.io/library/node:24-alpine AS build
WORKDIR /src
COPY package.json package-lock.json ./
RUN npm ci
COPY . . 
# The app shows this on screen (BuildInfo). There is no .git inside the
# build, so pass it in; otherwise it shows "dev @ <time>".
ARG BUILD_ID
ENV BUILD_ID=${BUILD_ID}
RUN npm run build

# The UNPRIVILEGED variant of the official Nginx image: Nginx runs as user
# "nginx" (UID 101), not root. A non-root process can't open ports below
# 1024, so it listens on 8080 (nginx.conf.template).
FROM docker.io/nginx/nginx-unprivileged:1.30-alpine
# Pull in security fixes published since the base image was built — ECR's
# scan found one CRITICAL CVE without this, zero with it (lesson 17 §11).
# Installing packages needs root, so switch to root for this one step only.
USER root
RUN apk upgrade --no-cache
USER 101
ENV BACKEND_URL=http://backend:3000
COPY nginx.conf.template /etc/nginx/templates/default.conf.template
COPY --from=build /src/dist /usr/share/nginx/html
EXPOSE 8080
HEALTHCHECK --interval=10s --timeout=3s --start-period=10s --start-interval=1s --retries=3 \
  CMD wget -qO- http://127.0.0.1:8080/ >/dev/null || exit 1
