#!/usr/bin/env bash
set -euo pipefail

SEED_DIR="/opt/ComfyUI-seed"
STORAGE_COMFY="/storage/ComfyUI"
EPHEMERAL_MODELS="/workspace/ComfyUI/models"
VENV_DIR="/opt/comfy-venv"

echo "=== [comfy-bootstrap] Preparing ephemeral model folders & temp dirs ==="
mkdir -p /workspace/tmp /workspace/logs
mkdir -p \
    "$EPHEMERAL_MODELS/inpaint" \
    "$EPHEMERAL_MODELS/ipadapter" \
    "$EPHEMERAL_MODELS/instantid" \
    "$EPHEMERAL_MODELS/diffusion_models" \
    "$EPHEMERAL_MODELS/clip" \
    "$EPHEMERAL_MODELS/vae" \
    "$EPHEMERAL_MODELS/vae_approx" \
    "$EPHEMERAL_MODELS/loras" \
    "$EPHEMERAL_MODELS/loras/QwenNSFW" \
    "$EPHEMERAL_MODELS/loras/WanNSFW" \
    "$EPHEMERAL_MODELS/loras/Flux" \
    "$EPHEMERAL_MODELS/text_encoders" \
    "$EPHEMERAL_MODELS/controlnet" \
    "$EPHEMERAL_MODELS/embeddings" \
    "$EPHEMERAL_MODELS/checkpoints" \
    "$EPHEMERAL_MODELS/upscale_models" \
    "$EPHEMERAL_MODELS/clip_vision" \
    "$EPHEMERAL_MODELS/sams" \
    "$EPHEMERAL_MODELS/sam2" \
    "$EPHEMERAL_MODELS/pulid" \
    "$EPHEMERAL_MODELS/grounding-dino" \
    "$EPHEMERAL_MODELS/detection" \
    "$EPHEMERAL_MODELS/model_patches" \
    "$EPHEMERAL_MODELS/latent_upscale_models" \
    "$EPHEMERAL_MODELS/audio_encoders" \
    "$EPHEMERAL_MODELS/LLM/GGUF"

mkdir -p /storage

echo "=== [comfy-bootstrap] Syncing ComfyUI seed -> $STORAGE_COMFY ==="
if [ ! -f "$STORAGE_COMFY/main.py" ]; then
    echo "[BOOTSTRAP] Fresh /storage/ComfyUI detected. Copying seed from $SEED_DIR ..."
    mkdir -p "$STORAGE_COMFY"
    cp -a "$SEED_DIR/." "$STORAGE_COMFY/"
else
    echo "[BOOTSTRAP] Existing /storage/ComfyUI found on volume. Syncing missing custom nodes only..."
    mkdir -p "$STORAGE_COMFY/custom_nodes"
    for node_path in "$SEED_DIR"/custom_nodes/*; do
        [ -d "$node_path" ] || continue
        node_name="$(basename "$node_path")"
        if [ ! -d "$STORAGE_COMFY/custom_nodes/$node_name" ]; then
            echo "[BOOTSTRAP] Adding missing node: $node_name"
            cp -a "$node_path" "$STORAGE_COMFY/custom_nodes/$node_name"
        fi
    done
fi

# Symlink /storage/ComfyUI/venv -> /opt/comfy-venv (saves ~10GB on 35GB /storage volume)
if [ -L "$STORAGE_COMFY/venv" ] || [ ! -e "$STORAGE_COMFY/venv" ]; then
    ln -sfn "$VENV_DIR" "$STORAGE_COMFY/venv"
fi

# Route /storage/ComfyUI/models -> /workspace/ComfyUI/models (ephemeral disk)
if [ -L "$STORAGE_COMFY/models" ]; then
    ln -sfn "$EPHEMERAL_MODELS" "$STORAGE_COMFY/models"
elif [ ! -e "$STORAGE_COMFY/models" ]; then
    ln -sfn "$EPHEMERAL_MODELS" "$STORAGE_COMFY/models"
else
    has_real_models="$(find "$STORAGE_COMFY/models" -type f \
        \( -iname '*.safetensors' -o -iname '*.ckpt' -o -iname '*.pth' -o -iname '*.pt' -o -iname '*.bin' -o -iname '*.gguf' -o -iname '*.onnx' \) \
        2>/dev/null | head -n 1 || true)"
    if [ -z "$has_real_models" ]; then
        echo "[BOOTSTRAP] Linking empty $STORAGE_COMFY/models -> $EPHEMERAL_MODELS"
        rm -rf "$STORAGE_COMFY/models"
        ln -sfn "$EPHEMERAL_MODELS" "$STORAGE_COMFY/models"
    else
        echo "[BOOTSTRAP] Permanent models detected in $STORAGE_COMFY/models; keeping them and enabling extra_model_paths.yaml"
        if [ ! -f "$STORAGE_COMFY/extra_model_paths.yaml" ]; then
            cp "$SEED_DIR/extra_model_paths.yaml" "$STORAGE_COMFY/extra_model_paths.yaml"
        fi
    fi
fi

# Ensure ComfyUI-Manager security_level = weak & allow_flagged_nodepack_install = true
mkdir -p "$STORAGE_COMFY/user/__manager"
for cfg in \
    "$STORAGE_COMFY/user/__manager/config.ini" \
    "$STORAGE_COMFY/user/default/ComfyUI-Manager/config.ini"; do
    if [ -f "$cfg" ]; then
        if grep -q '^security_level' "$cfg"; then
            sed -i 's/^security_level[[:space:]]*=.*/security_level = weak/' "$cfg"
        else
            echo "security_level = weak" >> "$cfg"
        fi
        if grep -q '^allow_flagged_nodepack_install' "$cfg"; then
            sed -i 's/^allow_flagged_nodepack_install[[:space:]]*=.*/allow_flagged_nodepack_install = true/' "$cfg"
        else
            echo "allow_flagged_nodepack_install = true" >> "$cfg"
        fi
    fi
done
if [ ! -f "$STORAGE_COMFY/user/__manager/config.ini" ]; then
    printf "[default]\nsecurity_level = weak\nallow_flagged_nodepack_install = true\n" > "$STORAGE_COMFY/user/__manager/config.ini"
fi

# Ensure ComfyUI-QwenVL auto attention_mode prefers flash/sdpa (even on pre-existing /storage volumes)
QWENVL_PY="$STORAGE_COMFY/custom_nodes/ComfyUI-QwenVL/py/AILab_QwenVL.py"
if [ -f "$QWENVL_PY" ] && [ -x "$VENV_DIR/bin/python" ]; then
    "$VENV_DIR/bin/python" - "$QWENVL_PY" <<'PY' || true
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
    print(f"[BOOTSTRAP] Patched {p} (auto -> flash/sdpa)")
PY
fi

# Ensure ComfyUI-QwenVL GGUF uses Llava15ChatHandler (JoyCaption) + Qwen35ChatHandler + CUDA VRAM pre-eviction
QWENVL_GGUF_PY="$STORAGE_COMFY/custom_nodes/ComfyUI-QwenVL/py/AILab_QwenVL_GGUF.py"
if [ -f "$QWENVL_GGUF_PY" ] && [ -x "$VENV_DIR/bin/python" ]; then
    "$VENV_DIR/bin/python" - "$QWENVL_GGUF_PY" <<'PY' || true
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
else:
    # Upgrade already-Qwen3.5-patched volumes to add JoyCaption/LLaVA handler
    marker_llava = 'any(tag in _mname_l for tag in ("joycaption", "llava"))'
    q35_branch = '            if any(tag in _mname_l for tag in ("qwen3.5", "qwen35", "qwen3.6", "qwen36", "qwen3.8", "qwen38")):'
    llava_plus_q35 = '''            if any(tag in _mname_l for tag in ("joycaption", "llava")):
                try:
                    from llama_cpp.llama_chat_format import Llava15ChatHandler

                    handler_cls = Llava15ChatHandler
                except ImportError:
                    handler_cls = None
            if handler_cls is None and any(tag in _mname_l for tag in ("qwen3.5", "qwen35", "qwen3.6", "qwen36", "qwen3.8", "qwen38")):'''
    if marker_llava not in txt and q35_branch in txt:
        txt = txt.replace(q35_branch, llava_plus_q35.replace("\n", nl), 1)
        changed = True
    old_kw = '''            if getattr(handler_cls, "__name__", "") == "Qwen35ChatHandler":
                mmproj_kwargs["enable_thinking"] = False
            else:
                mmproj_kwargs["force_reasoning"] = False'''
    new_kw = '''            _hname = getattr(handler_cls, "__name__", "")
            if _hname == "Llava15ChatHandler":
                mmproj_kwargs = {"clip_model_path": str(mmproj_path), "verbose": False}
            elif _hname == "Qwen35ChatHandler":
                mmproj_kwargs["enable_thinking"] = False
            else:
                mmproj_kwargs["force_reasoning"] = False'''
    if old_kw.replace("\n", nl) in txt:
        txt = txt.replace(old_kw.replace("\n", nl), new_kw.replace("\n", nl), 1)
        changed = True
    elif old_kw in txt:
        txt = txt.replace(old_kw, new_kw, 1)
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
    print(f"[BOOTSTRAP] Patched {p} (JoyCaption/LLaVA + Qwen35ChatHandler + CUDA VRAM pre-eviction)")
PY
fi

# Ensure ComfyUI-JoyCaption GGUF pre-evicts ComfyUI models when free VRAM is tight
JC_GGUF_PY="$STORAGE_COMFY/custom_nodes/ComfyUI-JoyCaption/JC_GGUF.py"
if [ -f "$JC_GGUF_PY" ] && [ -x "$VENV_DIR/bin/python" ]; then
    "$VENV_DIR/bin/python" - "$JC_GGUF_PY" <<'PY' || true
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
    print(f"[BOOTSTRAP] Patched {p} (CUDA VRAM pre-eviction)")
PY
fi

# Register Qwen3-VL-4B/8B Abliterated (HF + GGUF) in ComfyUI-QwenVL/custom_models.json (non-destructive)
QWENVL_DIR="$STORAGE_COMFY/custom_nodes/ComfyUI-QwenVL"
if [ -d "$QWENVL_DIR" ] && [ -x "$VENV_DIR/bin/python" ]; then
    "$VENV_DIR/bin/python" - "$QWENVL_DIR/custom_models.json" <<'PY' || true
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
changed = False
for k, v in {
    "Qwen3-VL-4B-Instruct-Abliterated": {
        "repo_id": "huihui-ai/Huihui-Qwen3-VL-4B-Instruct-abliterated",
        "default": False, "quantized": False,
        "vram_requirement": {"full": 9.0, "8bit": 5.0, "4bit": 3.0},
    },
    "Qwen3-VL-8B-Instruct-Abliterated": {
        "repo_id": "huihui-ai/Huihui-Qwen3-VL-8B-Instruct-abliterated",
        "default": False, "quantized": False,
        "vram_requirement": {"full": 17.0, "8bit": 9.5, "4bit": 5.5},
    },
}.items():
    if k not in data["hf_models"]:
        data["hf_models"][k] = v
        changed = True
for k, v in {
    "Huihui-Qwen3-VL-4B-Instruct-abliterated-GGUF": {
        "author": "noctrex", "repo_name": "Huihui-Qwen3-VL-4B-Instruct-abliterated-GGUF",
        "repo_id": "noctrex/Huihui-Qwen3-VL-4B-Instruct-abliterated-GGUF",
        "mmproj_file": "mmproj-F16.gguf",
        "model_files": [
            "Huihui-Qwen3-VL-4B-Instruct-abliterated-Q4_K_M.gguf",
            "Huihui-Qwen3-VL-4B-Instruct-abliterated-Q6_K.gguf",
            "Huihui-Qwen3-VL-4B-Instruct-abliterated-Q8_0.gguf",
        ],
        "defaults": {"context_length": 8192, "image_max_tokens": 4096, "n_batch": 512, "gpu_layers": -1},
    },
    "Huihui-Qwen3-VL-8B-Instruct-abliterated-GGUF": {
        "author": "noctrex", "repo_name": "Huihui-Qwen3-VL-8B-Instruct-abliterated-GGUF",
        "repo_id": "noctrex/Huihui-Qwen3-VL-8B-Instruct-abliterated-GGUF",
        "mmproj_file": "mmproj-F16.gguf",
        "model_files": [
            "Huihui-Qwen3-VL-8B-Instruct-abliterated-Q4_K_M.gguf",
            "Huihui-Qwen3-VL-8B-Instruct-abliterated-Q6_K.gguf",
            "Huihui-Qwen3-VL-8B-Instruct-abliterated-Q8_0.gguf",
        ],
        "defaults": {"context_length": 8192, "image_max_tokens": 4096, "n_batch": 512, "gpu_layers": -1},
    },
    "Qwen3.5-9B-Uncensored-HauhauCS-Aggressive": {
        "author": "HauhauCS", "repo_name": "Qwen3.5-9B-Uncensored-HauhauCS-Aggressive",
        "repo_id": "HauhauCS/Qwen3.5-9B-Uncensored-HauhauCS-Aggressive",
        "mmproj_file": "mmproj-Qwen3.5-9B-Uncensored-HauhauCS-Aggressive-BF16.gguf",
        "model_files": [
            "Qwen3.5-9B-Uncensored-HauhauCS-Aggressive-Q8_0.gguf",
            "Qwen3.5-9B-Uncensored-HauhauCS-Aggressive-Q6_K.gguf",
            "Qwen3.5-9B-Uncensored-HauhauCS-Aggressive-Q4_K_M.gguf",
            "Qwen3.5-9B-Uncensored-HauhauCS-Aggressive-BF16.gguf",
        ],
        "defaults": {"context_length": 8192, "image_max_tokens": 4096, "n_batch": 512, "gpu_layers": -1, "top_k": 0, "pool_size": 4194304},
    },
    "JoyCaption-Beta-One-GGUF": {
        "author": "mradermacher", "repo_name": "llama-joycaption-beta-one-hf-llava-GGUF",
        "repo_id": "mradermacher/llama-joycaption-beta-one-hf-llava-GGUF",
        "mmproj_file": "llama-joycaption-beta-one-llava-mmproj-model-f16.gguf",
        "model_files": [
            "llama-joycaption-beta-one-hf-llava.Q8_0.gguf",
            "llama-joycaption-beta-one-hf-llava.Q6_K.gguf",
            "llama-joycaption-beta-one-hf-llava.Q4_K_M.gguf",
        ],
        "defaults": {"context_length": 4096, "image_max_tokens": 1024, "n_batch": 512, "gpu_layers": -1},
    },
}.items():
    if k not in data["gguf_models"]:
        data["gguf_models"][k] = v
        changed = True
if changed or not os.path.isfile(p):
    with open(p, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2, ensure_ascii=False)
    print(f"[BOOTSTRAP] Updated {p} with Qwen3-VL-4B/8B Abliterated")
PY
fi

echo "=== [comfy-bootstrap] Done! ==="
