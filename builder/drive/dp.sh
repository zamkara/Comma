#!/bin/sh
# The hosted replica (cloud-1). Stores Drive bytes in MinIO and takes writes.
set -eu
until [ -s /state/dp.token ]; do sleep 2; done
SYNCH_DP_TOKEN=$(cat /state/dp.token)
SYNCH_DP_S3_SECRET_ACCESS_KEY=$(cat /config/storage-password)
export SYNCH_DP_TOKEN SYNCH_DP_S3_SECRET_ACCESS_KEY
exec synch-dp
