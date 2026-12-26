#!/bin/sh
# Installs the scalake program for this user:
#   curl -fsSL https://raw.githubusercontent.com/scalake/platform/main/install.sh | sh
#
# SCALAKE_INSTALL  Folder to install into, otherwise ~/.local/bin
# SCALAKE_URL      Where the files are, otherwise the latest release on GitHub
set -eu

fail() {
  echo "scalake install: $1" >&2
  exit 1
}

fetch() {
  if command -v curl >/dev/null; then curl -fsSL -o "$2" "$1"
  elif command -v wget >/dev/null; then wget -qO "$2" "$1"
  else fail "curl or wget is needed"
  fi
}

# All in a function, so that a script that is cut off does nothing
main() {
  case "$(uname -s)" in
    Linux) os=linux ;;
    Darwin) os=macos ;;
    *) fail "there is no binary for $(uname -s), only for Linux and macOS" ;;
  esac
  case "$(uname -m)" in
    x86_64 | amd64) arch=x86_64 ;;
    aarch64 | arm64) arch=aarch64 ;;
    *) fail "there is no binary for $(uname -m), only for x86_64 and aarch64" ;;
  esac
  url=${SCALAKE_URL:-https://github.com/scalake/platform/releases/latest/download}
  folder=${SCALAKE_INSTALL:-${HOME:?}/.local/bin}
  name=scalake-$arch-$os.tar.gz

  work=$(mktemp -d)
  trap 'rm -rf "${work:?}"' EXIT
  fetch "$url/$name" "$work/$name" || fail "cannot download $url/$name"
  fetch "$url/SHA256SUMS" "$work/SHA256SUMS" || fail "cannot download $url/SHA256SUMS"

  expected=$(awk -v name="$name" '$2 == name { print $1 }' "$work/SHA256SUMS")
  if command -v sha256sum >/dev/null; then found=$(sha256sum "$work/$name")
  else found=$(shasum -a 256 "$work/$name")
  fi
  if [ -z "$expected" ] || [ "${found%% *}" != "$expected" ]; then
    fail "$name is not the file that was released: its checksum differs. Nothing was installed"
  fi

  tar -xzf "$work/$name" -C "$work" scalake
  mkdir -p "$folder"
  # In one step, also if an older one is running
  cp "$work/scalake" "$folder/.scalake.new"
  chmod 755 "$folder/.scalake.new"
  mv -f "$folder/.scalake.new" "$folder/scalake"

  echo "Installed $("$folder/scalake" version | head -n 1) in $folder"
  case ":$PATH:" in
    *":$folder:"*) ;;
    *) echo "Add it to your PATH: export PATH=\"$folder:\$PATH\"" ;;
  esac
}

main
