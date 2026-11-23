#!/usr/bin/env bash
# Build the Flutter web app and deploy it to the devbox container behind bird.imadethis.site.
# Cloudflare caches .js aggressively (and sends max-age=4h to browsers), so the entry
# JS files get content-hashed names on every deploy.
set -euo pipefail
cd "$(dirname "$0")/.."
ENVFILE=${ENV_FILE:-env.local.json}   # LD keys live here (git-ignored); see env.example.json
[ -f "$ENVFILE" ] || { echo "missing $ENVFILE (copy env.example.json and fill in your keys)"; exit 1; }
flutter build web --release --dart-define-from-file="$ENVFILE" --dart-define=LEADERBOARD_URL="${LEADERBOARD_URL:-https://bird.imadethis.site/api}"
cd build/web
h=$(md5 -q main.dart.js 2>/dev/null || md5sum main.dart.js | cut -c1-32); h=${h:0:10}
mv main.dart.js "main.dart.$h.js"
sed -i.bak "s/main\.dart\.js/main.dart.$h.js/g" flutter_bootstrap.js
b=$(md5 -q flutter_bootstrap.js 2>/dev/null || md5sum flutter_bootstrap.js | cut -c1-32); b=${b:0:10}
mv flutter_bootstrap.js "flutter_bootstrap.$b.js"
sed -i.bak "s/flutter_bootstrap\.js/flutter_bootstrap.$b.js/g" index.html
rm -f *.bak
cd ../..
rsync -az --delete build/web/ 192.168.1.118:sites/bird/web/
echo "deployed main.dart.$h.js via flutter_bootstrap.$b.js"
