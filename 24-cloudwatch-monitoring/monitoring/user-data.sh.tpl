#!/bin/bash
# Boot script: Nginx (something to monitor), the CloudWatch agent with
# our config, and stress-ng to create load in class.
set -euxo pipefail
dnf install -y nginx amazon-cloudwatch-agent stress-ng

# A route that always fails, to produce 5xx errors on purpose (README §3.4).
cat > /etc/nginx/default.d/lab.conf <<'NGINX'
location = /fail { return 500 "simulated failure\n"; }
NGINX
systemctl enable --now nginx

cat > /opt/aws/amazon-cloudwatch-agent/etc/lab-config.json <<'JSON'
${agent_config}
JSON
/opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl \
  -a fetch-config -m ec2 -s -c file:/opt/aws/amazon-cloudwatch-agent/etc/lab-config.json
