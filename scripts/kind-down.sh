#!/usr/bin/env bash
# Deletes the local kind cluster and everything in it (including the
# Postgres data inside it).
set -euo pipefail
kind delete cluster --name "${CLUSTER_NAME:-wallet}"
