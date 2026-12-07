#!/bin/bash
# Prépare les outils embarqués dans l'application macOS, en binaires universels
# (Apple Silicon + Intel), dans build/tools :
#   - ffmpeg       binaires statiques du projet eugeneware/ffmpeg-static
#   - whisper-cli  compilé depuis les sources de whisper.cpp
#   - yt-dlp       exécutable autonome officiel, pour les vidéos YouTube
#   - qjs          QuickJS-NG, l'interpréteur JavaScript dont yt-dlp a besoin
# Avec eux, l'application ne dépend ni de Homebrew ni d'aucune installation.
#
# Nécessite cmake et les Xcode Command Line Tools. À lancer avant app/build.sh.

set -euo pipefail

FFMPEG_TAG="b6.1.1"
WHISPER_TAG="v1.9.6"
QJS_TAG="v0.18.0"
# yt-dlp : toujours la dernière version, YouTube rendant vite les anciennes inutilisables.
YTDLP_URL="https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp_macos"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/tools"
WORK="$ROOT/build/vendor"

command -v cmake >/dev/null || { echo "cmake introuvable (brew install cmake)" >&2; exit 1; }

rm -rf "$OUT"
mkdir -p "$OUT" "$WORK"
cd "$WORK"

echo "==> ffmpeg $FFMPEG_TAG"
for arch in arm64 x64; do
  if [ ! -s "ffmpeg-$arch" ]; then
    curl -fL --retry 3 -o "ffmpeg-$arch.gz" \
      "https://github.com/eugeneware/ffmpeg-static/releases/download/$FFMPEG_TAG/ffmpeg-darwin-$arch.gz"
    gunzip -f "ffmpeg-$arch.gz"
  fi
done
lipo -create -output "$OUT/ffmpeg" ffmpeg-arm64 ffmpeg-x64
chmod +x "$OUT/ffmpeg"
curl -fsL --retry 3 -o "$OUT/ffmpeg.LICENSE" \
  "https://github.com/eugeneware/ffmpeg-static/releases/download/$FFMPEG_TAG/darwin-arm64.LICENSE"

echo "==> whisper.cpp $WHISPER_TAG"
if [ ! -d whisper.cpp ]; then
  git clone --quiet --depth 1 --branch "$WHISPER_TAG" https://github.com/ggml-org/whisper.cpp.git
fi

# Une compilation par architecture, puis fusion : les options vectorielles
# (AVX côté Intel, NEON côté Apple Silicon) ne se mélangent pas dans une
# compilation universelle unique. GGML_NATIVE=OFF évite de calquer le binaire
# sur le processeur de la machine qui compile.
build_whisper() { # architecture, options cmake supplémentaires…
  local arch="$1"; shift
  cmake -S whisper.cpp -B "whisper-$arch" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES="$arch" \
    -DCMAKE_SYSTEM_PROCESSOR="$arch" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=13.0 \
    -DBUILD_SHARED_LIBS=OFF \
    -DGGML_NATIVE=OFF \
    -DGGML_OPENMP=OFF \
    -DWHISPER_BUILD_TESTS=OFF \
    -DWHISPER_BUILD_SERVER=OFF \
    -DWHISPER_SDL2=OFF \
    "$@" > "whisper-$arch.configure.log" 2>&1 || { tail -n 30 "whisper-$arch.configure.log" >&2; exit 1; }
  cmake --build "whisper-$arch" --target whisper-cli -j "$(sysctl -n hw.ncpu)" \
    > "whisper-$arch.build.log" 2>&1 || { tail -n 40 "whisper-$arch.build.log" >&2; exit 1; }
}

# Apple Silicon : calcul sur la carte graphique (Metal), bibliothèque de shaders
# incluse dans le binaire pour qu'il reste autonome.
build_whisper arm64 -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON
# Intel : processeur seul. Metal y est peu fiable sur les puces graphiques intégrées.
build_whisper x86_64 -DGGML_METAL=OFF

lipo -create -output "$OUT/whisper-cli" whisper-arm64/bin/whisper-cli whisper-x86_64/bin/whisper-cli
chmod +x "$OUT/whisper-cli"
cp whisper.cpp/LICENSE "$OUT/whisper.cpp.LICENSE"

echo "==> yt-dlp"
curl -fL --retry 3 -o "$OUT/yt-dlp" "$YTDLP_URL"
chmod +x "$OUT/yt-dlp"
curl -fsL --retry 3 -o "$OUT/yt-dlp.LICENSE" "https://raw.githubusercontent.com/yt-dlp/yt-dlp/master/LICENSE"

echo "==> QuickJS-NG $QJS_TAG"
for arch in arm64 x86_64; do
  [ -s "qjs-$QJS_TAG-$arch" ] || curl -fL --retry 3 -o "qjs-$QJS_TAG-$arch" \
    "https://github.com/quickjs-ng/quickjs/releases/download/$QJS_TAG/qjs-darwin-$arch"
done
lipo -create -output "$OUT/qjs" "qjs-$QJS_TAG-arm64" "qjs-$QJS_TAG-x86_64"
chmod +x "$OUT/qjs"
curl -fsL --retry 3 -o "$OUT/quickjs.LICENSE" "https://raw.githubusercontent.com/quickjs-ng/quickjs/$QJS_TAG/LICENSE"

cat > "$OUT/LICENSES.txt" <<EOF
Ce dossier contient des programmes tiers.

ffmpeg — binaire statique redistribué sans modification
  Licence : GNU General Public License v3 (voir ffmpeg.LICENSE)
  Binaires : https://github.com/eugeneware/ffmpeg-static (version $FFMPEG_TAG)
  Sources :  https://ffmpeg.org/download.html

whisper-cli — compilé depuis les sources de whisper.cpp $WHISPER_TAG
  Licence : MIT (voir whisper.cpp.LICENSE)
  Projet :  https://github.com/ggml-org/whisper.cpp

yt-dlp — exécutable officiel redistribué sans modification ($("$OUT/yt-dlp" --version))
  Licence : Unlicense (voir yt-dlp.LICENSE) ; l'exécutable embarque Python et
            des bibliothèques tierces, détaillées dans le dépôt du projet
  Projet :  https://github.com/yt-dlp/yt-dlp

qjs — QuickJS-NG $QJS_TAG, binaires officiels fusionnés en binaire universel
  Licence : MIT (voir quickjs.LICENSE)
  Projet :  https://github.com/quickjs-ng/quickjs
EOF

# lipo invalide les signatures d'origine, et un binaire non signé ne se lance
# pas sur Apple Silicon : signature locale de chaque outil.
codesign --force --sign - "$OUT/ffmpeg" "$OUT/whisper-cli" "$OUT/qjs"

echo "==> Vérification"
for tool in ffmpeg whisper-cli qjs; do
  printf '    %-12s %s\n' "$tool" "$(lipo -archs "$OUT/$tool")"
  # Dépendances hors système : il ne doit y en avoir aucune.
  # (otool répète le nom du fichier, suivi de « : », pour chaque architecture.)
  extra="$(otool -L "$OUT/$tool" | grep -v ':$' | grep -v -E '^[[:space:]]*(/usr/lib/|/System/)' || true)"
  if [ -n "$extra" ]; then
    echo "    $tool dépend de bibliothèques non système :" >&2
    echo "$extra" >&2
    exit 1
  fi
done
"$OUT/ffmpeg" -version | head -n 1
"$OUT/whisper-cli" --help 2>&1 | grep -m1 -i 'usage' || true
printf '    yt-dlp       %s (%s)\n' "$("$OUT/yt-dlp" --version)" "$(lipo -archs "$OUT/yt-dlp")"
printf '    qjs          %s\n' "$("$OUT/qjs" --version 2>&1 | head -n 1)"
du -sh "$OUT" | awk '{print "    taille : "$1}'
echo "OK : $OUT"
