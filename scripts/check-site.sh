#!/usr/bin/env bash
# Checks the static site before publishing. Usage: scripts/check-site.sh [dir=site]. Exit 0 = pass.
# Portable: runs on macOS and Linux.
dir=${1:-site}
fail=0
bad() { echo "FAIL: $1" >&2; fail=1; }

[[ -f $dir/index.html ]] || { echo "FAIL: $dir/index.html missing" >&2; exit 1; }

# Local href/src targets exist (relative to the page; # and query stripped).
for page in "$dir"/*.html; do
  base=$(dirname "$page")
  while read -r ref; do
    case $ref in
      http://*|https://*|mailto:*|data:*|\#*|"") continue ;;
      /MetalFlow/*) continue ;;  # 404.html's <base>
    esac
    target=${ref%%[?#]*}
    [[ -z $target ]] && continue
    if [[ $target == /* ]]; then p=$dir$target; else p=$base/$target; fi
    [[ -e $p ]] || bad "$page: $ref points at a missing file"
  done < <(grep -oE '(href|src)="[^"]*"' "$page" | sed -E 's/^(href|src)="//; s/"$//')
done

# No off-site scripts or stylesheets.
for f in "$dir"/*.html; do
  while read -r l; do [[ -n $l ]] && bad "$f: off-site script: $l"; done < <(grep -oE '<script[^>]*src="https?://[^"]*"' "$f")
  while read -r l; do [[ -n $l ]] && bad "$f: off-site stylesheet: $l"; done < <(grep -oE '<link[^>]*rel="stylesheet"[^>]*href="https?://[^"]*"' "$f")
  while read -r l; do [[ -n $l ]] && bad "$f: off-site stylesheet: $l"; done < <(grep -oE '<link[^>]*href="https?://[^"]*"[^>]*rel="stylesheet"' "$f")
done
while read -r l; do [[ -n $l ]] && bad "off-site CSS reference: $l"; done < <(grep -nE "@import|url\([\"']?https?:" "$dir"/*.css 2>/dev/null)

# Weight (every file under the site directory).
total=0
while read -r f; do
  n=$(wc -c < "$f"); total=$((total + n))
done < <(find "$dir" -type f)
(( total <= 1572864 )) || bad "site weighs $total bytes, over 1572864"
echo "weight: $total bytes"

idx=$dir/index.html
grep -q '<meta name="viewport"' "$idx" || bad "index.html lacks a viewport meta"
grep -q '<title>[^<]' "$idx" || bad "index.html lacks a title"
grep -q 'prefers-color-scheme' "$dir/style.css" 2>/dev/null || bad "style.css lacks prefers-color-scheme"
grep -q 'Experimental' "$idx" || bad "index.html lacks the word Experimental"
# Nothing private.
if grep -rnE '/Users/|/home/[a-z]|[A-Za-z0-9._-]+@[A-Za-z0-9-]+\.[a-z]' "$dir" --include='*.html' --include='*.css' --include='*.js' --include='*.svg'; then bad "private-looking path or email in site"; fi
if command -v xmllint >/dev/null 2>&1; then
  xmllint --html --noout "$idx" 2>&1 | grep -v "^$" | grep -iE "error|parser" | grep -vE "Tag (header|nav|main|section|article|figure|figcaption|footer) invalid" | while read -r l; do bad "xmllint: $l"; done
fi

(( fail == 0 )) && echo "site ok"
exit $fail
