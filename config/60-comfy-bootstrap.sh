# Sourced by vastai/base-image entrypoint BEFORE supervisord starts.
# IMPORTANT: Do NOT use 'set -e' or 'exit' in this file!

if [ -x /usr/local/bin/comfy-bootstrap.sh ]; then
    /usr/local/bin/comfy-bootstrap.sh || echo "[WARN] comfy-bootstrap.sh returned non-zero status"
fi

# Register ComfyUI in Vast.ai Instance Portal (8188 external -> 18188 internal)
_comfy_port="${COMFYUI_PORT:-18188}"
if [ -n "${PORTAL_CONFIG:-}" ]; then
    case "$PORTAL_CONFIG" in
        *":${_comfy_port}:"*|*":ComfyUI"*) ;;
        *) export PORTAL_CONFIG="${PORTAL_CONFIG}|localhost:8188:${_comfy_port}:/:ComfyUI" ;;
    esac
fi
unset _comfy_port
