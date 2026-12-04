#!/usr/bin/env bash
set -euo pipefail

NODES_FILE="/opt/nodes.txt"
CUSTOM_NODES_DIR="/opt/ComfyUI-seed/custom_nodes"
VENV_PY="/opt/comfy-venv/bin/python"
CONSTRAINTS="/opt/torch-constraints.txt"
TORCH_IDX="${TORCH_INDEX_URL:-https://download.pytorch.org/whl/cu128}"
UV_COMMON_ARGS=(--python "$VENV_PY" --no-cache --extra-index-url "$TORCH_IDX" --index-strategy unsafe-best-match -c "$CONSTRAINTS")

mkdir -p "$CUSTOM_NODES_DIR"
cd "$CUSTOM_NODES_DIR"

echo "=== [1/2] Cloning custom nodes ==="
failed_clones=0
while IFS= read -r line || [ -n "$line" ]; do
    line="$(echo "$line" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    [[ -z "$line" || "$line" == \#* ]] && continue

    url="$(echo "$line" | awk '{print $1}')"
    target="$(echo "$line" | awk '{print $2}')"
    if [ -z "$target" ]; then
        target="$(basename "$url" .git)"
    fi

    if [ -d "$CUSTOM_NODES_DIR/$target" ]; then
        echo "[SKIP] Already cloned: $target"
        continue
    fi

    echo "[CLONE] $url -> $target"
    if ! git clone --depth 1 "$url" "$CUSTOM_NODES_DIR/$target"; then
        echo "[WARN] Failed to clone $url (continuing)"
        failed_clones=$((failed_clones + 1))
    fi
done < "$NODES_FILE"
echo "Failed clones: ${failed_clones}"

echo "=== [2/2] Installing custom node requirements (with PyTorch & SageAttention constraints) ==="
for req in "$CUSTOM_NODES_DIR"/*/requirements.txt; do
    [ -f "$req" ] || continue
    node_name="$(basename "$(dirname "$req")")"
    echo "[PIP] Installing requirements for $node_name ..."

    # Strip comments/blank lines, inline comments, and Windows-only / protected packages
    sed 's/[[:space:]]*#.*$//' "$req" \
        | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' \
        | grep -Ev '^$' \
        | grep -Ev '^(torch|torchvision|torchaudio|xformers|triton|onnxruntime|tensorrt|pythonnet|sageattention|sageattn3|nunchaku|flash-attn|flash_attn)([[:space:]=<>!~;\[]|$)' \
        > /tmp/filtered_req.txt || true

    if [ ! -s /tmp/filtered_req.txt ]; then
        continue
    fi

    if ! uv pip install "${UV_COMMON_ARGS[@]}" -r /tmp/filtered_req.txt; then
        echo "[WARN] Batch install failed for $node_name, retrying line-by-line..."
        while IFS= read -r pkg || [ -n "$pkg" ]; do
            pkg="$(echo "$pkg" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
            [[ -z "$pkg" || "$pkg" == \#* ]] && continue
            uv pip install "${UV_COMMON_ARGS[@]}" "$pkg" || \
                echo "[WARN] Skipped failing package '$pkg' in $node_name"
        done < /tmp/filtered_req.txt
    fi
done
rm -f /tmp/filtered_req.txt

echo "=== Verifying PyTorch, comfy-kitchen & accelerators were NOT downgraded ==="
"$VENV_PY" -c "import torch, triton, sageattention; print('torch:', torch.__version__, 'cuda:', torch.version.cuda, 'triton:', triton.__version__, 'sageattention:', sageattention.__file__)"
uv pip list --python "$VENV_PY" | grep -iE '^(torch|torchvision|torchaudio|comfy-kitchen|triton|sageattention|sageattn3|nunchaku|av|gdown)\b' || true
