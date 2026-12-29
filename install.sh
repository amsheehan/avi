#!/bin/sh
set -eu

fail() {
  printf 'avi installer: %s\n' "$*" >&2
  exit 1
}

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
  printf 'Usage: sh install.sh <release-tag>\nKeep the release tarball and its .sha256 file beside install.sh.\n'
  exit 0
fi
[ "$#" -eq 1 ] || fail 'usage: sh install.sh <release-tag>'
tag=$1
case "$tag" in
  *[!a-zA-Z0-9.-]*) fail "invalid release tag: $tag" ;;
  v[0-9]*) ;;
  *) fail "invalid release tag: $tag" ;;
esac

source_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
archive=avi-$tag.tar.gz
[ -f "$source_dir/$archive" ] && [ -f "$source_dir/$archive.sha256" ] ||
  fail "put $archive and $archive.sha256 beside install.sh"

if command -v sha256sum >/dev/null 2>&1; then
  checksum=$(cd "$source_dir" && sha256sum "$archive")
else
  command -v shasum >/dev/null 2>&1 || fail 'install sha256sum or shasum'
  checksum=$(cd "$source_dir" && shasum -a 256 "$archive")
fi
[ "$checksum" = "$(cat "$source_dir/$archive.sha256")" ] || fail "checksum mismatch for $archive"

command -v git >/dev/null 2>&1 || fail 'install Git first'
command -v nvim >/dev/null 2>&1 || fail 'install Neovim 0.10 or newer first'
nvim --headless -u NONE -i NONE '+lua if vim.fn.has("nvim-0.10") == 0 then vim.cmd("cquit") end' +qa ||
  fail 'install Neovim 0.10 or newer first'

root=${XDG_DATA_HOME:-"$HOME/.local/share"}/avi
bin=${AVI_BIN_DIR:-"$HOME/.local/bin"}
case "$root" in /*) ;; *) fail 'XDG_DATA_HOME must be an absolute path' ;; esac
case "$bin" in /*) ;; *) fail 'AVI_BIN_DIR must be an absolute path' ;; esac
mkdir -p "$root/releases" "$bin"
release=$root/releases/$tag
launcher=$bin/avi
lock=$root/.install-lock
stage=
link_stage=
mkdir "$lock" 2>/dev/null || fail "could not acquire $lock; check for another install in progress"
cleanup() {
  [ -z "$stage" ] || rm -rf "$stage"
  [ -z "$link_stage" ] || rm -rf "$link_stage"
  rmdir "$lock"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

if [ -L "$launcher" ]; then
  case "$(readlink "$launcher")" in
    "$root"/releases/*/avi) ;;
    *) fail "move or remove the existing launcher at $launcher before installing" ;;
  esac
elif [ -e "$launcher" ]; then
  fail "move or remove the existing file at $launcher before installing"
fi

if [ -e "$release" ] || [ -L "$release" ]; then
  [ -f "$release/.sha256" ] && [ "$(cat "$release/.sha256")" = "$checksum" ] &&
    [ -x "$release/avi" ] || fail "release directory already exists with different contents: $release"
else
  stage=$(mktemp -d "$root/.install.XXXXXX")
  tar -xzf "$source_dir/$archive" -C "$stage"
  payload=$stage/avi-$tag
  [ -x "$payload/avi" ] && [ -f "$payload/init.lua" ] &&
    [ -f "$payload/lua/avi/cli.lua" ] || fail 'archive is missing the Avi runtime'
  "$payload/avi" --help >/dev/null
  printf '%s\n' "$checksum" > "$payload/.sha256"
  mv "$payload" "$release"
fi

link_stage=$(mktemp -d "$bin/.avi-link.XXXXXX")
ln -s "$release/avi" "$link_stage/avi"
mv -f "$link_stage/avi" "$launcher"

printf 'Installed Avi %s at %s\n' "$tag" "$launcher"
case ":$PATH:" in
  *":$bin:"*) ;;
  *) printf 'Add %s to PATH to run avi by name.\n' "$bin" ;;
esac
