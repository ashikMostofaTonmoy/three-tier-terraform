#!/bin/bash
# Lesson 18 Docker host. Installs Docker (lesson 17 §6.2, automated),
# creates the stack's secrets ONCE, and installs /opt/weather/deploy.sh,
# the only thing a deploy runs. No app is started here: the first GitHub
# Actions run (or a manual deploy.sh) does that.
set -euxo pipefail
exec > /var/log/user-data.log 2>&1

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y ca-certificates curl
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
  > /etc/apt/sources.list.d/docker.list
apt-get update
apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
usermod -aG docker ubuntu
snap install aws-cli --classic

mkdir -p /opt/weather

# Secrets live only on this instance: generated here, never in Git, never
# in GitHub. Hex = letters and digits only, safe inside DATABASE_URL.
# Written once; a re-run keeps the existing passwords (and the data).
if [ ! -f /opt/weather/.env ]; then
  cat > /opt/weather/.env <<ENV
POSTGRES_USER=app
POSTGRES_PASSWORD=$(openssl rand -hex 16)
POSTGRES_DB=weather
GRAFANA_ADMIN_PASSWORD=$(openssl rand -hex 12)
HTTP_PORT=80
IMAGE_PREFIX=${image_prefix}
COMPOSE_PROFILES=monitoring
ENV
  chmod 600 /opt/weather/.env
fi

cat > /opt/weather/deploy.sh <<'DEPLOY'
#!/bin/bash
# deploy.sh <release>  —  run release <release> (a short Git SHA).
#   1. download that release's compose bundle from S3 into /opt/weather/app
#   2. pull that release's images from ECR
#   3. docker compose up: only containers whose image or config changed
#      are recreated; volumes (the database) are kept.
# Rolling back = running it again with an older SHA.
set -euo pipefail
REL=$${1:?usage: deploy.sh <release-sha>}
aws s3 cp "s3://${bucket}/releases/$REL/bundle.tgz" /tmp/bundle.tgz --region ${aws_region} --only-show-errors
# Always the same folder: Compose compares bind-mount paths too, so a new
# folder per release would recreate every container, changed or not.
rm -rf /opt/weather/app && mkdir -p /opt/weather/app
tar -xzf /tmp/bundle.tgz -C /opt/weather/app

aws ecr get-login-password --region ${aws_region} \
  | docker login --username AWS --password-stdin ${registry} >/dev/null

cd /opt/weather/app/18-docker-compose
export IMAGE_TAG=$REL # the shell beats .env, so this picks the release
docker compose --env-file /opt/weather/.env pull --quiet
docker compose --env-file /opt/weather/.env up -d --no-build --remove-orphans --wait --wait-timeout 180
echo "$REL" > /opt/weather/RELEASE
docker compose --env-file /opt/weather/.env ps --format 'table {{.Service}}\t{{.Image}}\t{{.Status}}'
DEPLOY
chmod 755 /opt/weather/deploy.sh

docker version
docker compose version
