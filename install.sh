#!/bin/bash
# Installe video2transcript et ses dépendances sur macOS.
#   ./install.sh            installe
#   ./install.sh --uninstall  retire la commande (garde Homebrew, le modèle et le cache)

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
MODEL_DIR="$HOME/.whisper/models"
MODEL="$MODEL_DIR/ggml-large-v3-turbo.bin"
MODEL_URL="https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin"

say()  { printf '\033[1m==>\033[0m %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }
fail() { printf '\033[31mErreur :\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(uname -s)" = "Darwin" ] || fail "cet installateur est prévu pour macOS."

bin_dir() {
  if command -v brew >/dev/null 2>&1 && [ -w "$(brew --prefix)/bin" ]; then
    printf '%s' "$(brew --prefix)/bin"
  else
    printf '%s' "$HOME/.local/bin"
  fi
}

if [ "${1:-}" = "--uninstall" ]; then
  for d in "$(bin_dir)" "$HOME/.local/bin" /opt/homebrew/bin /usr/local/bin; do
    if [ -f "$d/video2transcript" ]; then rm -f "$d/video2transcript"; say "retiré : $d/video2transcript"; fi
  done
  note "Restent en place : $MODEL (1,6 Go) et ~/Library/Caches/video2transcript"
  exit 0
fi

say "Homebrew"
if ! command -v brew >/dev/null 2>&1; then
  fail "Homebrew est requis. L'installer avec :
    /bin/bash -c \"\$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)\"
puis relancer ./install.sh"
fi
note "ok ($(brew --prefix))"

say "ffmpeg"
if command -v ffmpeg >/dev/null 2>&1 && command -v ffprobe >/dev/null 2>&1; then note "déjà installé"; else brew install ffmpeg; fi

say "whisper.cpp"
if command -v whisper-cli >/dev/null 2>&1; then note "déjà installé"; else brew install whisper-cpp; fi

say "Modèle Whisper large-v3-turbo"
if [ -s "$MODEL" ]; then
  note "déjà présent ($MODEL)"
else
  mkdir -p "$MODEL_DIR"
  note "téléchargement (~1,6 Go)…"
  curl -fL --progress-bar -o "$MODEL.part" "$MODEL_URL" || { rm -f "$MODEL.part"; fail "téléchargement du modèle impossible"; }
  mv "$MODEL.part" "$MODEL"
fi

say "Commande video2transcript"
BIN="$(bin_dir)"
mkdir -p "$BIN"
install -m 755 "$HERE/video2transcript" "$BIN/video2transcript"
note "installée : $BIN/video2transcript"
case ":$PATH:" in
  *":$BIN:"*) : ;;
  *) note "ajouter au PATH :  echo 'export PATH=\"$BIN:\$PATH\"' >> ~/.zshrc && source ~/.zshrc" ;;
esac

say "Vérification"
if ! command -v claude >/dev/null 2>&1; then
  note "Claude Code n'est pas installé (nécessaire pour l'étape de rédaction) :"
  note "  curl -fsSL https://claude.ai/install.sh | bash"
  note "  puis lancer « claude » une fois pour se connecter."
fi
"$BIN/video2transcript" --doctor || true

printf '\nPrêt. Essayer :  video2transcript --help\n'
