#!/usr/bin/env bash
#
# Assembles the GitHub Pages site into _site/ (or the directory given).
#
# site/ holds the hand-written pages and the app guides' frame
# (guide.template.html); the guides themselves are Markdown in docs/guide/,
# rendered into guide/ by scripts/build-guides.py so the same text reads
# on GitHub and in gwmd. The screenshots and app icon are not
# copied into it but taken from docs/images/ and assets/ here, so the
# README and the site always show the same images and
# scripts/regen-readme-assets.sh refreshes both at once. The site's own
# logo, site/images/glyphwire_logo.svg, is an amber recolour of the app
# icon to match the gruvbox palette in style.css, used everywhere on the
# site including the screenshot window frames.
#
# .github/workflows/pages.yml runs this and publishes the result. To
# preview locally:
#
#   scripts/build-site.sh && python3 -m http.server -d _site 8000
#
# Usage:  scripts/build-site.sh [out_dir]

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

out_dir="${1:-_site}"

rm -rf "$out_dir"
mkdir -p "$out_dir/images"

cp -r site/. "$out_dir/"
rm "$out_dir/guide.template.html"
python3 scripts/build-guides.py "$out_dir"
cp docs/images/*.png "$out_dir/images/"
cp assets/glyphwire_icon.svg assets/glyphwire_icon.png "$out_dir/images/"

# GitHub Pages serves every file with max-age=600 and no way to change it,
# and a browser restoring a tab (phones especially) may reuse a cached copy
# for longer than that. A page from a new deploy could then be drawn with
# the previous deploy's style.css: the guides came up as bare Markdown
# until a hard reload. Tagging the stylesheet link with a hash of its
# contents gives each version of the CSS its own URL, so a new page never
# picks up an old stylesheet.
css_hash="$(sha256sum "$out_dir/style.css" | cut -c1-12)"
find "$out_dir" -name '*.html' -exec \
    sed -i -E "s#href=\"((\.\./)?style\.css)\"#href=\"\1?v=$css_hash\"#" {} +

# GitHub Pages runs Jekyll over a plain upload unless told not to, which
# would skip any path starting with an underscore.
touch "$out_dir/.nojekyll"

echo "site assembled in $out_dir/"
