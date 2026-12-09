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

echo "=== Installing JamePeng CUDA 12.8 Vision llama-cpp-python (Qwen3.5/Qwen3-VL GPU offload) ==="
LLAMA_CPP_WHL="https://github.com/JamePeng/llama-cpp-python/releases/download/v0.4.10-cu128-linux-20261205/llama_cpp_python-0.4.10%2Bcu128-cp312-cp312-linux_x86_64.whl"
if curl -fsIL "$LLAMA_CPP_WHL" >/dev/null 2>&1; then
    uv pip install --python "$VENV_PY" --no-cache --force-reinstall --no-deps "$LLAMA_CPP_WHL"
    echo "[OK] Installed JamePeng CUDA 12.8 llama-cpp-python (v0.4.10+cu128)"
else
    echo "[WARN] JamePeng llama-cpp-python cu128 wheel unreachable; keeping existing build"
fi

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

echo "=== Patching ComfyUI-QwenVL GGUF (JoyCaption/LLaVA + Qwen35ChatHandler + CUDA VRAM pre-eviction) ==="
QWENVL_GGUF_PY="$CUSTOM_NODES_DIR/ComfyUI-QwenVL/py/AILab_QwenVL_GGUF.py"
if [ -f "$QWENVL_GGUF_PY" ]; then
    "$VENV_PY" - "$QWENVL_GGUF_PY" <<'PY'
import sys
p = sys.argv[1]
txt = open(p, encoding="utf-8").read()
nl = "\r\n" if "\r\n" in txt else "\n"
changed = False
old_h = """        if has_mmproj:
            handler_cls = None
            try:
                from llama_cpp.llama_chat_format import Qwen3VLChatHandler

                handler_cls = Qwen3VLChatHandler
            except ImportError:
                try:
                    from llama_cpp.llama_chat_format import Qwen25VLChatHandler

                    handler_cls = Qwen25VLChatHandler
                except ImportError:
                    raise RuntimeError(
                        "[QwenVL] Missing Qwen VL chat handler in llama_cpp. Install the correct fork/wheel. See docs/GGUF_MANUAL_INSTALL.md"
                    )

            mmproj_kwargs = {
                "clip_model_path": str(mmproj_path),
                "image_max_tokens": img_max,
                "force_reasoning": False,
                "verbose": False,
            }"""
new_h = """        if has_mmproj:
            handler_cls = None
            _mname_l = model_path.name.lower()
            if any(tag in _mname_l for tag in ("joycaption", "llava")):
                try:
                    from llama_cpp.llama_chat_format import Llava15ChatHandler

                    handler_cls = Llava15ChatHandler
                except ImportError:
                    handler_cls = None
            if handler_cls is None and any(tag in _mname_l for tag in ("qwen3.5", "qwen35", "qwen3.6", "qwen36", "qwen3.8", "qwen38")):
                try:
                    from llama_cpp.llama_chat_format import Qwen35ChatHandler

                    handler_cls = Qwen35ChatHandler
                except ImportError:
                    handler_cls = None
            if handler_cls is None:
                try:
                    from llama_cpp.llama_chat_format import Qwen3VLChatHandler

                    handler_cls = Qwen3VLChatHandler
                except ImportError:
                    try:
                        from llama_cpp.llama_chat_format import Qwen25VLChatHandler

                        handler_cls = Qwen25VLChatHandler
                    except ImportError:
                        raise RuntimeError(
                            "[QwenVL] Missing Qwen VL chat handler in llama_cpp. Install the correct fork/wheel. See docs/GGUF_MANUAL_INSTALL.md"
                        )

            mmproj_kwargs = {
                "clip_model_path": str(mmproj_path),
                "image_max_tokens": img_max,
                "verbose": False,
            }
            _hname = getattr(handler_cls, "__name__", "")
            if _hname == "Llava15ChatHandler":
                mmproj_kwargs = {"clip_model_path": str(mmproj_path), "verbose": False}
            elif _hname == "Qwen35ChatHandler":
                mmproj_kwargs["enable_thinking"] = False
            else:
                mmproj_kwargs["force_reasoning"] = False"""
if old_h in txt:
    txt = txt.replace(old_h, new_h, 1)
    changed = True
elif old_h.replace("\n", "\r\n") in txt:
    txt = txt.replace(old_h.replace("\n", "\r\n"), new_h.replace("\n", "\r\n"), 1)
    changed = True

old_stop = 'stop=["<|im_end|>", "<|im_start|>"],'
new_stop = 'stop=["<|im_end|>", "<|im_start|>", "<|eot_id|>", "<|end_of_text|>"],'
if old_stop in txt:
    txt = txt.replace(old_stop, new_stop, 1)
    changed = True

old_load = '        self.llm = Llama(**llm_kwargs_filtered)'
marker = 'comfy.model_management as _mm'
new_load = """        if device_kind == "cuda" and n_gpu_layers != 0 and torch.cuda.is_available():
            try:
                need_bytes = model_path.stat().st_size + (mmproj_path.stat().st_size if has_mmproj else 0) + (3 << 30)
                free_bytes, _ = torch.cuda.mem_get_info()
                if free_bytes < need_bytes:
                    import comfy.model_management as _mm
                    print(f"[QwenVL] Free VRAM ({free_bytes / (1024**3):.1f} GiB) < needed ({need_bytes / (1024**3):.1f} GiB); unloading ComfyUI cached models...")
                    _mm.unload_all_models()
                    _mm.soft_empty_cache()
                    gc.collect()
                    torch.cuda.empty_cache()
            except Exception as _exc:
                print(f"[QwenVL] VRAM pre-eviction skipped: {_exc}")
        self.llm = Llama(**llm_kwargs_filtered)"""
if marker not in txt and old_load in txt:
    txt = txt.replace(old_load, new_load.replace("\n", nl), 1)
    changed = True

if changed:
    open(p, "w", encoding="utf-8").write(txt)
    print(f"[PATCH] Patched {p} (JoyCaption/LLaVA + Qwen35ChatHandler + CUDA VRAM pre-eviction)")
else:
    print(f"[PATCH] {p} already patched or pattern unchanged")
PY
    "$VENV_PY" -m py_compile "$QWENVL_GGUF_PY"
fi

echo "=== Patching ComfyUI-JoyCaption GGUF (CUDA VRAM pre-eviction) ==="
JC_GGUF_PY="$CUSTOM_NODES_DIR/ComfyUI-JoyCaption/JC_GGUF.py"
if [ -f "$JC_GGUF_PY" ]; then
    "$VENV_PY" - "$JC_GGUF_PY" <<'PY'
import sys
p = sys.argv[1]
txt = open(p, encoding="utf-8").read()
nl = "\r\n" if "\r\n" in txt else "\n"
marker = "comfy.model_management as _mm"
anchor = '        return Llama('
patch = """        if n_gpu_layers != 0 and torch.cuda.is_available():
            try:
                need_bytes = Path(local_path).stat().st_size + Path(mmproj_path).stat().st_size + (2 << 30)
                free_bytes, _ = torch.cuda.mem_get_info()
                if free_bytes < need_bytes:
                    import comfy.model_management as _mm
                    print(f"[JoyCaption GGUF] Free VRAM ({free_bytes/(1024**3):.1f} GiB) < needed ({need_bytes/(1024**3):.1f} GiB); unloading ComfyUI cached models...")
                    _mm.unload_all_models()
                    _mm.soft_empty_cache()
                    gc.collect()
                    torch.cuda.empty_cache()
            except Exception as _exc:
                print(f"[JoyCaption GGUF] VRAM pre-eviction skipped: {_exc}")
        return Llama("""
if marker not in txt and anchor in txt:
    txt = txt.replace(anchor, patch.replace("\n", nl), 1)
    open(p, "w", encoding="utf-8").write(txt)
    print(f"[PATCH] Patched {p} (CUDA VRAM pre-eviction)")
else:
    print(f"[PATCH] {p} already patched or pattern unchanged")
PY
    "$VENV_PY" -m py_compile "$JC_GGUF_PY"
fi

echo "=== Registering Uncensored Qwen-VL / Qwen3.5-9B models in ComfyUI-QwenVL/custom_models.json ==="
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
data["gguf_models"].setdefault("Qwen3.5-9B-Uncensored-HauhauCS-Aggressive", {
    "author": "HauhauCS",
    "repo_name": "Qwen3.5-9B-Uncensored-HauhauCS-Aggressive",
    "repo_id": "HauhauCS/Qwen3.5-9B-Uncensored-HauhauCS-Aggressive",
    "mmproj_file": "mmproj-Qwen3.5-9B-Uncensored-HauhauCS-Aggressive-BF16.gguf",
    "model_files": [
        "Qwen3.5-9B-Uncensored-HauhauCS-Aggressive-Q8_0.gguf",
        "Qwen3.5-9B-Uncensored-HauhauCS-Aggressive-Q6_K.gguf",
        "Qwen3.5-9B-Uncensored-HauhauCS-Aggressive-Q4_K_M.gguf",
        "Qwen3.5-9B-Uncensored-HauhauCS-Aggressive-BF16.gguf",
    ],
    "defaults": {"context_length": 8192, "image_max_tokens": 4096, "n_batch": 512, "gpu_layers": -1, "top_k": 0, "pool_size": 4194304},
})
data["gguf_models"].setdefault("JoyCaption-Beta-One-GGUF", {
    "author": "mradermacher",
    "repo_name": "llama-joycaption-beta-one-hf-llava-GGUF",
    "repo_id": "mradermacher/llama-joycaption-beta-one-hf-llava-GGUF",
    "mmproj_file": "llama-joycaption-beta-one-llava-mmproj-model-f16.gguf",
    "model_files": [
        "llama-joycaption-beta-one-hf-llava.Q8_0.gguf",
        "llama-joycaption-beta-one-hf-llava.Q6_K.gguf",
        "llama-joycaption-beta-one-hf-llava.Q4_K_M.gguf",
    ],
    "defaults": {"context_length": 4096, "image_max_tokens": 1024, "n_batch": 512, "gpu_layers": -1},
})
with open(p, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2, ensure_ascii=False)
print(f"[PATCH] Updated {p} with Qwen3-VL-4B/8B Abliterated, Qwen3.5-9B & JoyCaption-Beta-One")
PY
fi

echo "=== Verifying PyTorch, comfy-kitchen, accelerate & accelerators were NOT downgraded ==="
"$VENV_PY" -c "
import torch, triton, sageattention, transformers, accelerate, llama_cpp
from llama_cpp.llama_chat_format import Llava15ChatHandler, Qwen35ChatHandler, Qwen3VLChatHandler
from transformers.utils import is_accelerate_available
from accelerate.utils.memory import clear_device_cache
print('torch:', torch.__version__, 'cuda:', torch.version.cuda, 'triton:', triton.__version__, 'sageattention:', sageattention.__file__)
print('transformers:', transformers.__version__, 'accelerate:', accelerate.__version__, 'is_accelerate_available:', is_accelerate_available())
assert is_accelerate_available(), f'accelerate {accelerate.__version__} incompatible with transformers {transformers.__version__}'
"
uv pip list --python "$VENV_PY" | grep -iE '^(torch|torchvision|torchaudio|comfy-kitchen|triton|accelerate|transformers|sageattention|sageattn3|nunchaku|av|gdown)\b' || true
