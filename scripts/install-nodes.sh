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
    # Also strip 'accelerate' so old pins (e.g. ComfyUI-BrushNet accelerate<0.32) never downgrade it
    sed 's/[[:space:]]*#.*$//' "$req" \
        | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' \
        | grep -Ev '^$' \
        | grep -Ev '^(torch|torchvision|torchaudio|xformers|triton|onnxruntime|tensorrt|pythonnet|accelerate|sageattention|sageattn3|nunchaku|flash-attn|flash_attn)([[:space:]=<>!~;\[]|$)' \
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

echo "=== Ensuring accelerate>=1.1.0 (compatible with transformers & diffusers) ==="
uv pip install "${UV_COMMON_ARGS[@]}" --upgrade "accelerate>=1.1.0"

echo "=== Patching ComfyUI-QwenVL auto attention_mode (avoid SageAttention FP8 NaN) ==="
QWENVL_PY="$CUSTOM_NODES_DIR/ComfyUI-QwenVL/py/AILab_QwenVL.py"
if [ -f "$QWENVL_PY" ]; then
    "$VENV_PY" - "$QWENVL_PY" <<'PY'
import re, sys
p = sys.argv[1]
txt = open(p, encoding="utf-8").read()
pat = re.compile(
    r'([ \t]*# Auto mode:[^\r\n]*\r?\n)([ \t]*)if sage_attn_available\(\):(\r?\n[ \t]*print\("\[QwenVL\] Auto mode: Using SageAttention"\)\r?\n[ \t]*return "sage")'
)
new_txt, n = pat.subn(
    r'\1\2if False and sage_attn_available():  # Patched: avoid FP8 NaN in auto mode; explicit "sage" still works\3',
    txt,
    count=1,
)
if n:
    open(p, "w", encoding="utf-8").write(new_txt)
    print(f"[PATCH] Patched {p} (auto -> flash/sdpa)")
else:
    print(f"[PATCH] {p} already patched or pattern unchanged")
PY
    "$VENV_PY" -m py_compile "$QWENVL_PY"
fi

echo "=== Registering Qwen3-VL-4B/8B Abliterated (HF + GGUF) in ComfyUI-QwenVL/custom_models.json ==="
QWENVL_DIR="$CUSTOM_NODES_DIR/ComfyUI-QwenVL"
if [ -d "$QWENVL_DIR" ]; then
    "$VENV_PY" - "$QWENVL_DIR/custom_models.json" <<'PY'
import json, os, sys
p = sys.argv[1]
data = {}
if os.path.isfile(p):
    try:
        data = json.load(open(p, encoding="utf-8")) or {}
    except Exception:
        data = {}
data.setdefault("hf_models", {})
data.setdefault("gguf_models", {})
data["hf_models"].setdefault("Qwen3-VL-4B-Instruct-Abliterated", {
    "repo_id": "huihui-ai/Huihui-Qwen3-VL-4B-Instruct-abliterated",
    "default": False,
    "quantized": False,
    "vram_requirement": {"full": 9.0, "8bit": 5.0, "4bit": 3.0},
})
data["hf_models"].setdefault("Qwen3-VL-8B-Instruct-Abliterated", {
    "repo_id": "huihui-ai/Huihui-Qwen3-VL-8B-Instruct-abliterated",
    "default": False,
    "quantized": False,
    "vram_requirement": {"full": 17.0, "8bit": 9.5, "4bit": 5.5},
})
data["gguf_models"].setdefault("Huihui-Qwen3-VL-4B-Instruct-abliterated-GGUF", {
    "author": "noctrex",
    "repo_name": "Huihui-Qwen3-VL-4B-Instruct-abliterated-GGUF",
    "repo_id": "noctrex/Huihui-Qwen3-VL-4B-Instruct-abliterated-GGUF",
    "mmproj_file": "mmproj-F16.gguf",
    "model_files": [
        "Huihui-Qwen3-VL-4B-Instruct-abliterated-Q4_K_M.gguf",
        "Huihui-Qwen3-VL-4B-Instruct-abliterated-Q6_K.gguf",
        "Huihui-Qwen3-VL-4B-Instruct-abliterated-Q8_0.gguf",
    ],
    "defaults": {"context_length": 8192, "image_max_tokens": 4096, "n_batch": 512, "gpu_layers": -1},
})
data["gguf_models"].setdefault("Huihui-Qwen3-VL-8B-Instruct-abliterated-GGUF", {
    "author": "noctrex",
    "repo_name": "Huihui-Qwen3-VL-8B-Instruct-abliterated-GGUF",
    "repo_id": "noctrex/Huihui-Qwen3-VL-8B-Instruct-abliterated-GGUF",
    "mmproj_file": "mmproj-F16.gguf",
    "model_files": [
        "Huihui-Qwen3-VL-8B-Instruct-abliterated-Q4_K_M.gguf",
        "Huihui-Qwen3-VL-8B-Instruct-abliterated-Q6_K.gguf",
        "Huihui-Qwen3-VL-8B-Instruct-abliterated-Q8_0.gguf",
    ],
    "defaults": {"context_length": 8192, "image_max_tokens": 4096, "n_batch": 512, "gpu_layers": -1},
})
with open(p, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2, ensure_ascii=False)
print(f"[PATCH] Updated {p} with Qwen3-VL-4B/8B Abliterated (HF + GGUF)")
PY
fi

echo "=== Verifying PyTorch, comfy-kitchen, accelerate & accelerators were NOT downgraded ==="
"$VENV_PY" -c "
import torch, triton, sageattention, transformers, accelerate
from transformers.utils import is_accelerate_available
from accelerate.utils.memory import clear_device_cache
print('torch:', torch.__version__, 'cuda:', torch.version.cuda, 'triton:', triton.__version__, 'sageattention:', sageattention.__file__)
print('transformers:', transformers.__version__, 'accelerate:', accelerate.__version__, 'is_accelerate_available:', is_accelerate_available())
assert is_accelerate_available(), f'accelerate {accelerate.__version__} incompatible with transformers {transformers.__version__}'
"
uv pip list --python "$VENV_PY" | grep -iE '^(torch|torchvision|torchaudio|comfy-kitchen|triton|accelerate|transformers|sageattention|sageattn3|nunchaku|av|gdown)\b' || true
