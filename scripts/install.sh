#!/bin/sh
# Helper for manual installations

set -e

usage() {
    cat <<'EOF'
Usage: install.sh [--translations] [--backend=<name>]

Install Tily into /usr/local.

    --translations    Include translations (requires gettext).
    --backend=<name>  Select the daemon backend (default: embedded).
    -h, --help        Show this help message.
EOF
}

translations=false
backend=embedded
for arg in "$@"; do
    case "$arg" in
        --translations) translations=true ;;
        --backend=*) backend=${arg#--backend=} ;;
        -h|--help) usage; exit 0 ;;
        *)
            printf 'Unknown option: %s\n' "$arg" >&2
            usage >&2
            exit 2
            ;;
    esac
done

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

DESTDIR="$stage" zig build --release=safe --prefix /usr/local -Dbackend="$backend"
if [ "$translations" = true ]; then
    DESTDIR="$stage" zig build --prefix /usr/local install-translations
fi

sudo cp -R "$stage/usr/local/." /usr/local
