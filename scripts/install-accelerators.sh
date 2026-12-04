#!/usr/bin/env bash
set -euo pipefail

VENV_PY="/opt/comfy-venv/bin/python"
CONSTRAINTS="/opt/torch-constraints.txt"
export CUDA_HOME="${CUDA_HOME:-/usr/local/cuda}"
export PATH="${CUDA_HOME}/bin:${PATH}"
export TORCH_CUDA_ARCH_LIST="${TORCH_CUDA_ARCH_LIST:-12.0}"
export EXT_PARALLEL="${EXT_PARALLEL:-1}"
export MAX_JOBS="${MAX_JOBS:-2}"
BUILD_SAGEATTN3="${BUILD_SAGEATTN3:-false}"

echo "=== [accelerators] Environment check ==="
nvcc --version
"$VENV_PY" -c "import torch, triton; print('torch:', torch.__version__, 'cuda:', torch.version.cuda, 'triton:', triton.__version__)"
echo "TORCH_CUDA_ARCH_LIST=${TORCH_CUDA_ARCH_LIST} EXT_PARALLEL=${EXT_PARALLEL} MAX_JOBS=${MAX_JOBS} BUILD_SAGEATTN3=${BUILD_SAGEATTN3}"

echo "=== [1/3] Building SageAttention 2.2.0+ (sm_120 Blackwell) from source ==="
rm -rf /tmp/SageAttention
git clone --depth 1 https://github.com/thu-ml/SageAttention.git /tmp/SageAttention

# Cap nvcc internal threads from 8 -> 2 so 16GB CI runners never OOM
"$VENV_PY" - << 'PYEOF'
from pathlib import Path
p = Path("/tmp/SageAttention/setup.py")
txt = p.read_text(encoding="utf-8")
if '"--threads=8"' in txt:
    txt = txt.replace('"--threads=8"', '"--threads=2"')
    p.write_text(txt, encoding="utf-8")
    print("Patched SageAttention/setup.py: --threads=8 -> --threads=2")
PYEOF

uv pip install --python "$VENV_PY" --no-cache --no-build-isolation --no-deps /tmp/SageAttention

echo "=== Verifying SageAttention 2 compiled extensions ==="
find /opt/comfy-venv/lib -path '*/sageattention/*.so' -print
"$VENV_PY" -c "import sageattention; print('sageattention imported OK:', sageattention.__file__)"

echo "=== [2/3] Optional SageAttention 3 Blackwell FP4 (sageattn3, sm_120a) ==="
if [ "$BUILD_SAGEATTN3" = "true" ] && [ -f /tmp/SageAttention/sageattention3_blackwell/setup.py ]; then
    "$VENV_PY" - << 'PYEOF'
from pathlib import Path
p = Path("/tmp/SageAttention/sageattention3_blackwell/setup.py")
txt = p.read_text(encoding="utf-8")
txt = txt.replace(
    "cc_major, cc_minor = torch.cuda.get_device_capability()",
    "cc_major, cc_minor = torch.cuda.get_device_capability() if torch.cuda.is_available() else (12, 0)",
    1,
)
txt = txt.replace('["--threads", "4"]', '["--threads", "1"]')
p.write_text(txt, encoding="utf-8")
print("Patched sageattention3_blackwell/setup.py for GPU-less low-RAM sm_120a build")
PYEOF

    if LIBRARY_PATH="${CUDA_HOME}/lib64/stubs:${LIBRARY_PATH:-}" \
       MAX_JOBS=1 \
       uv pip install --python "$VENV_PY" --no-cache --no-build-isolation --no-deps /tmp/SageAttention/sageattention3_blackwell; then
        echo "[OK] SageAttention 3 (sageattn3) compiled successfully for sm_120a!"
        find /opt/comfy-venv/lib -name 'fp4*_cuda*.so' -print
    else
        echo "[WARN] SageAttention 3 build failed; continuing with SageAttention 2.2.0+"
    fi
else
    echo "[SKIP] BUILD_SAGEATTN3=${BUILD_SAGEATTN3} (SageAttention 2.2.0+ is the ComfyUI-compatible backend; CUTLASS FP4 skipped on 16GB CI runner)"
fi
rm -rf /tmp/SageAttention

echo "=== [3/3] Installing Nunchaku (SVDQuant FP4/INT4 for Blackwell) ==="
TORCH_MM="$("$VENV_PY" -c "import torch; p=torch.__version__.split('+')[0].split('.'); print(f'{p[0]}.{p[1]}')")"
NUNCHAKU_VER="${NUNCHAKU_VER:-1.2.1}"
NUNCHAKU_WHL="https://github.com/nunchaku-tech/nunchaku/releases/download/v${NUNCHAKU_VER}/nunchaku-${NUNCHAKU_VER}+cu12.8torch${TORCH_MM}-cp312-cp312-linux_x86_64.whl"
echo "Checking Nunchaku wheel: ${NUNCHAKU_WHL}"
if curl -fsIL "${NUNCHAKU_WHL}" >/dev/null 2>&1; then
    uv pip install --python "$VENV_PY" --no-cache --no-deps "${NUNCHAKU_WHL}"
    echo "[OK] Installed Nunchaku ${NUNCHAKU_VER} for cu12.8 + torch ${TORCH_MM}"
else
    echo "[WARN] No prebuilt Nunchaku wheel found for torch ${TORCH_MM}; skipping"
fi

echo "=== Updating /opt/torch-constraints.txt to protect accelerators ==="
uv pip freeze --python "$VENV_PY" \
    | grep -iE '^(torch|torchvision|torchaudio|comfy-kitchen|triton|sageattention|sageattn3|nunchaku)==' \
    > "$CONSTRAINTS"
cat "$CONSTRAINTS"
