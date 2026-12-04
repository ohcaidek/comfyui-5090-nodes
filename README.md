# ComfyUI + Nodes (RTX 5090 / Blackwell + SageAttention)

Docker image for Vast.ai (`ghcr.io/ohcaidek/comfyui-5090-nodes:latest`) containing **ComfyUI + custom nodes only** (including `#Node` and `#MiniMax-H3` packs from `comfyuizz 2.ipynb`, **without** automatic model downloads).

## Highlights

- **Base Image:** `vastai/base-image:cuda-12.8.1-auto` (CUDA 12.8.1 + cuDNN devel + Ubuntu 24.04 + Vast.ai Portal / Jupyter / Caddy).
- **RTX 5090 (`sm_120`) Acceleration Stack:**
  - PyTorch `cu128` + Triton + `torch.compile` toolchain
  - `comfy-kitchen` (NVFP4 / FP8 / INT8 quantized kernels)
  - **SageAttention 2.2.0+** compiled for `TORCH_CUDA_ARCH_LIST="12.0"` (`_qattn_sm80`, `_qattn_sm89`, `_fused`)
  - **SageAttention 3 (`sageattn3`)** optional via `BUILD_SAGEATTN3=true` (`workflow_dispatch`)
  - **Nunchaku** (SVDQuant INT4/FP4 prebuilt wheel for `cu12.8`)
- **Storage Split (Vast.ai 35 GB Volume Safe):**
  - Python venv lives in `/opt/comfy-venv` (symlinked to `/storage/ComfyUI/venv`)
  - `/storage/ComfyUI/models` routes to ephemeral `/workspace/ComfyUI/models`
  - No automatic model downloader — download only the models you need into `/workspace/ComfyUI/models/<category>/`
- **SageAttention Usage:**
  - Recommended: leave `USE_SAGE_ATTENTION=false` (default) and use **ComfyUI-KJNodes → Patch Sage Attention** (`sageattn_qk_int8_pv_fp16_cuda` or `sageattn_qk_int8_pv_fp8_cuda++`) per workflow to avoid black frames on Wan/Qwen/MiniMax-H3.
  - Global mode: pass `-e USE_SAGE_ATTENTION="true"` in Vast.ai Docker Options to add `--use-sage-attention` to ComfyUI args.

## Vast.ai Template Settings

- **Image:** `ghcr.io/ohcaidek/comfyui-5090-nodes:latest`
- **Launch Mode:** `Jupyter + SSH` (`Use Jupyter Lab interface` **UNCHECKED**)
- **On-start Script:** `entrypoint.sh`
- **Docker Options:**
  ```text
  -p 1111:1111 -p 8080:8080 -p 8188:8188 -e OPEN_BUTTON_PORT="1111" -e OPEN_BUTTON_TOKEN="1" -e JUPYTER_DIR="/" -e DATA_DIRECTORY="/workspace/" -e PORTAL_CONFIG="localhost:1111:11111:/:Instance Portal|localhost:8188:18188:/:ComfyUI|localhost:8080:18080:/:Jupyter|localhost:8080:18080:/terminals/1:Jupyter Terminal"
  ```
- **Persistent Volume (optional):** Mount your 35 GB volume at `/storage` (never `/workspace`).
