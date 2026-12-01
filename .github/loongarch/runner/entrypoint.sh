#!/bin/bash
#
# Container entrypoint for the LoongArch actions runner.
#
# First start registers the runner (RUNNER_URL / RUNNER_TOKEN / RUNNER_NAME /
# RUNNER_LABELS), later starts only exec run.sh because .runner exists.
# The token is a short-lived registration token, so it is only needed the first
# time a container is created.

set -euo pipefail

cd /home/runner

# The runner refuses to run as root unless this is set; containers run as root.
export RUNNER_ALLOW_RUNASROOT=1

if [[ ! -f .runner ]]; then
    : "${RUNNER_URL:?RUNNER_URL is required for the first start}"
    : "${RUNNER_TOKEN:?RUNNER_TOKEN is required for the first start}"
    : "${RUNNER_NAME:?RUNNER_NAME is required for the first start}"

    echo "Registering ${RUNNER_NAME} with ${RUNNER_URL}"
    ./config.sh \
        --unattended \
        --replace \
        --disableupdate \
        --url "$RUNNER_URL" \
        --token "$RUNNER_TOKEN" \
        --name "$RUNNER_NAME" \
        --labels "${RUNNER_LABELS:-}" \
        --work _work
fi

exec ./run.sh
