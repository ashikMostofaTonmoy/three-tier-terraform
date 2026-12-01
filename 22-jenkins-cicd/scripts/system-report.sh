#!/bin/bash
# A small system report, run by Jenkins on a Linux agent (README §8).
# Exits non-zero if the root file system is over THRESHOLD % full, so the
# Jenkins stage turns red.
set -euo pipefail
THRESHOLD=${THRESHOLD:-90}

echo "host      : $(hostname)"
echo "os        : $(. /etc/os-release && echo "$PRETTY_NAME")"
echo "user      : $(id -un)"
echo "cpus      : $(nproc)"
echo "memory    : $(free -h | awk '/^Mem/ {print $3 " used of " $2}')"

used=$(df --output=pcent / | tail -1 | tr -dc '0-9')
echo "disk /    : ${used}% used (limit ${THRESHOLD}%)"
if [ "$used" -gt "$THRESHOLD" ]; then
  echo "FAIL: disk / is over ${THRESHOLD}%"
  exit 1
fi
echo "OK"
