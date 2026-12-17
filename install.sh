#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_ROOT="${XDG_DATA_HOME:-$HOME/.local/share}/noctalia/plugins"
TARGET="${PLUGIN_ROOT}/arch-ultra"

chmod +x "${REPO_DIR}"/scripts/*

mkdir -p "${PLUGIN_ROOT}"

if [[ -e "${TARGET}" && ! -L "${TARGET}" ]]; then
    echo "Refusing to overwrite existing non-symlink directory: ${TARGET}" >&2
    echo "Move or remove it first, then re-run ./install.sh." >&2
    exit 1
fi

ln -sfn "${REPO_DIR}" "${TARGET}"
echo "Linked ${TARGET} -> ${REPO_DIR}"

if command -v noctalia >/dev/null 2>&1; then
    if noctalia msg plugins enable local/arch-ultra >/dev/null 2>&1; then
        echo "Enabled Noctalia plugin: local/arch-ultra"
    else
        echo "Noctalia shell is not running right now; enable 'local/arch-ultra' once Noctalia starts."
    fi
else
    echo "Noctalia CLI not found in PATH; enable 'local/arch-ultra' from Noctalia Settings."
fi
