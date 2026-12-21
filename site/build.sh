#!/bin/sh
# Puts the site together in _site/: the page and the brand files it shows (nothing else from the repo).
# Used by .github/workflows/pages.yml; locally: sh site/build.sh && python3 -m http.server -d _site
set -eu
cd "$(dirname "$0")/.."
rm -rf _site
mkdir -p _site/brand/logo _site/brand/png _site/brand/promo _site/brand/screenshots
cp site/index.html site/privacy.html site/style.css site/main.js _site/
cp brand/logo/pebble-slate.svg brand/logo/pebble-white.svg _site/brand/logo/
cp brand/png/pebble-3d-ball.png brand/png/lockup-slate.png brand/png/lockup-white.png brand/png/app-icon-light.png _site/brand/png/
cp brand/promo/iphone.png brand/promo/mac.png brand/promo/social-preview.png _site/brand/promo/
cp -R brand/screenshots/iphone _site/brand/screenshots/
touch _site/.nojekyll
# A new page never takes an old stylesheet or script from the browser's cache (Pages lets them be kept 10 min).
v=$(git rev-parse --short HEAD 2>/dev/null || date +%s)
sed -i.bak "s/?v=dev/?v=$v/g" _site/index.html && rm _site/index.html.bak
