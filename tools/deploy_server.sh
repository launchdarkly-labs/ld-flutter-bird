#!/usr/bin/env bash
# Deploy the leaderboard server to the devbox (docker compose, behind the bird-web nginx at /api/).
# Never touches leaderboard.env (holds LD_SDK_KEY) or the data volume.
set -euo pipefail
cd "$(dirname "$0")/../server"
HOST=${DEPLOY_HOST:-192.168.1.118}
DIR=sites/bird/leaderboard
(npm test --silent) || { echo "tests failed, not deploying"; exit 1; }
rsync -az --delete --exclude node_modules --exclude data --exclude '*.test.js' --exclude leaderboard.env ./ "$HOST:$DIR/"
ssh "$HOST" "cd $DIR && [ -f leaderboard.env ] || { printf '# LD_SDK_KEY=sdk-...\n' > leaderboard.env; chmod 600 leaderboard.env; }; docker compose up -d --build 2>&1 | tail -3"
sleep 3
curl -fsS "${HEALTH_URL:-https://bird.imadethis.site/api/healthz}" && echo " <- healthy"
