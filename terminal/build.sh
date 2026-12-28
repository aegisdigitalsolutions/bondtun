#!/bin/sh
# Makes terminal.html, the one file both apps ship, from terminal.src.html and
# xterm.js (MIT) at the versions below. Run it after changing either.
# --check: only says whether terminal.html is up to date.
set -eu
XTERM=6.0.0
FIT=0.11.0
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
npm pack --silent "@xterm/xterm@$XTERM" "@xterm/addon-fit@$FIT" >/dev/null
for f in xterm-xterm xterm-addon-fit; do mkdir "$f"; tar xzf "$f"-[0-9]*.tgz -C "$f"; done
node - "$here/terminal.src.html" "$work/terminal.html" <<'JS'
const fs = require('fs')
const [src, out] = process.argv.slice(2)
const read = f => fs.readFileSync(f, 'utf8').replace(/\n?\/\/# sourceMappingURL=.*$/m, '').trim()
const parts = {
  'xterm.css': read('xterm-xterm/package/css/xterm.css'),
  'xterm.js': read('xterm-xterm/package/lib/xterm.js'),
  'addon-fit.js': read('xterm-addon-fit/package/lib/addon-fit.js'),
}
for (const [name, body] of Object.entries(parts))
  if (/<\/(script|style)/i.test(body)) throw new Error(name + ' would end its own tag')
fs.writeFileSync(out, fs.readFileSync(src, 'utf8').replace(/\/\*@([\w.-]+)@\*\//g, (_, n) => parts[n]))
JS
if [ "${1:-}" = --check ]; then
  cmp -s terminal.html "$here/terminal.html" || { echo "terminal.html is out of date: run terminal/build.sh"; exit 1; }
  echo "terminal.html is up to date"
else
  cp terminal.html "$here/terminal.html"
  cp xterm-xterm/package/LICENSE "$here/xterm-LICENSE.txt"
  echo "made $here/terminal.html"
fi
