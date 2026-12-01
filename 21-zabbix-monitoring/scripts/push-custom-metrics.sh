#!/bin/bash
# Pushes two custom metrics to Zabbix with zabbix_sender (README §8.4).
# Host name and proxy address come from the agent config (Hostname=,
# ServerActive=), so the script works unchanged on any host with agent 2.
#
# Install:  sudo install -m 755 push-custom-metrics.sh /usr/local/bin/
# Schedule (as user "zabbix", which can read the agent config - no root needed):
#   echo "* * * * * zabbix /usr/local/bin/push-custom-metrics.sh >/dev/null 2>&1" \
#     | sudo tee /etc/cron.d/zabbix-custom-metrics
CONF=/etc/zabbix/zabbix_agent2.conf

ORDERS=$(( RANDOM % 100 ))                      # stand-in for a real app number
STATUS="backup OK at $(date -u +%H:%M) UTC"     # stand-in for a real job result

# One line per value: "<host> <key> <value>"; "-" means "Hostname from -c".
# "-i -" reads those lines from stdin: no temporary file needed.
printf -- '- app.orders.count %s\n- app.backup.status "%s"\n' "$ORDERS" "$STATUS" \
  | zabbix_sender -c "$CONF" -i -
