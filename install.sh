#!/bin/zsh
# Compila e instala OpenForti Bar en /Applications y la abre.
set -e
cd ${0:A:h}
# Sin versión explícita, usa la última del CHANGELOG: con "0.0.0-dev" el actualizador de la app
# la reemplazaba por la última release de GitHub (más antigua que el código local).
VERSION=${1:-$(sed -n 's/^## \[\([0-9.]*\)\].*/\1/p' CHANGELOG.md | head -1)}
./build.sh $VERSION
pkill -x OpenFortiBar || true
rm -rf /Applications/OpenFortiBar.app
cp -R build/OpenFortiBar.app /Applications/
open /Applications/OpenFortiBar.app
