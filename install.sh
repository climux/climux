#!/bin/sh
set -eu

REPO="climux/climux"
BIN="climux"
INSTALL_DIR="${INSTALL_DIR:-$HOME/.local/bin}"

need() { command -v "$1" >/dev/null 2>&1 || { echo "climux install: missing '$1'" >&2; exit 1; }; }
need curl
need tar

os="$(uname -s)"
arch="$(uname -m)"
case "${os}-${arch}" in
  Linux-x86_64)   target="x86_64-linux-musl" ;;
  Linux-aarch64|Linux-arm64) target="aarch64-linux-musl" ;;
  Darwin-x86_64)  target="x86_64-macos" ;;
  Darwin-arm64)   target="aarch64-macos" ;;
  FreeBSD-amd64)  target="x86_64-freebsd" ;;
  FreeBSD-arm64|FreeBSD-aarch64) target="aarch64-freebsd" ;;
  *) echo "climux install: unsupported platform ${os}-${arch}" >&2; exit 1 ;;
esac

url="https://github.com/${REPO}/releases/latest/download/${BIN}-${target}.tar.gz"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT INT TERM

echo "climux: downloading ${url}"
curl -fsSL "$url" -o "$tmp/climux.tar.gz"
tar -xzf "$tmp/climux.tar.gz" -C "$tmp"

mkdir -p "$INSTALL_DIR"
install -m 0755 "$tmp/${BIN}-${target}" "$INSTALL_DIR/$BIN"
echo "climux: installed to $INSTALL_DIR/$BIN"
case ":$PATH:" in
  *":$INSTALL_DIR:"*) ;;
  *) echo "climux: note: $INSTALL_DIR is not in PATH" >&2 ;;
esac
