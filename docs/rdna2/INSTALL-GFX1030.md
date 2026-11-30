# Installing this fork's vLLM on a gfx1030 (RDNA2) box

Two ways up. **Path A (container)** is recommended: it carries TheRock ROCm 7.14, a PyTorch 2.12
compiled for gfx1030, Triton, and this fork — no host toolchain at all. Path B builds everything on
the host. What never changes: the host needs only a working `amdgpu` kernel driver (plus, for
multi-card rigs, the kernel line, power caps and clocks from [`../../PRODUCTION.md`](../../PRODUCTION.md);
the patched-driver shortcut is [`../../hwconfig/dkms/`](../../hwconfig/dkms/)).

Never mix the two paths' ROCm: if you use the container, do not install ROCm on the host, and do
not mount a host `/opt/rocm` into the image.

## Path A — prebuilt container

Host needs: an AMD GPU (gfx103x), the `amdgpu` driver, Docker, ≥ 16 GB RAM for toy models,
≥ 40 GB free disk for the image (≈ 15 GB) plus caches.

```bash
sudo apt install -y docker.io     # or docker-ce per Docker's docs
docker pull ghcr.io/leapdragon/vllm-rdna2-qwen:latest
```

**Smoke test — a small model on one card** (fits an 8 GB W6800; any standard OpenAI-server model
works, this is just an example):

```bash
docker run --rm -it --network=host \
  --device /dev/kfd --device /dev/dri \
  --group-add "$(getent group render | cut -d: -f3)" --group-add "$(getent group video | cut -d: -f3)" \
  --ipc=host --ulimit memlock=-1 --security-opt seccomp=unconfined \
  -e HF_HUB_OFFLINE=0 -v "$HOME/.cache/huggingface:/root/.cache/huggingface" \
  -v vllm-cache:/compile-cache \
  ghcr.io/leapdragon/vllm-rdna2-qwen:latest \
  vllm serve Qwen/Qwen2.5-1.5B-Instruct-GPTQ-Int4 --gpu-memory-utilization 0.8
```

Anything after the image name bypasses the tuned launcher and runs verbatim inside the gfx1030
environment (`containers/entrypoint.sh`) — plain `vllm`, `python3`, `bash`, `tools/rdna2/*`.
The image ships `HF_HUB_OFFLINE=1`, so pass `-e HF_HUB_OFFLINE=0` when you want Hugging Face
downloads; keep the HF cache volume so weights survive between runs.

**Serving Qwen3.8-Flash-Next as tuned** (the configuration behind every number in
[RESULTS.md](RESULTS.md)) needs **4× 32 GB gfx103x cards, TP=4, ≥ 96 GB RAM** — not a single-card
box. Follow [containers/README.md](../../containers/README.md) top to bottom for the weights
downloads (103 GB), the tuned `docker run`, the knobs, and boot times.

## Path B — build on the host

For when you cannot use containers. Long path, exact pins and traps in
[README.md](README.md) §3–4; summary of what it involves:

1. **TheRock ROCm 7.14** installed at `/opt/rocm` (no distro ROCm — the 7.14 line comes from the
   pinned tarballs named in `containers/README.md` §"Why the base is built the way it is").
2. **PyTorch/Triton/torchvision compiled for gfx1030** — TheRock publishes no gfx103X wheels, so:

   ```bash
   uv venv --python 3.12 ~/venvs/vllm-rdna2-qwen && source ~/venvs/vllm-rdna2-qwen/bin/activate
   tools/rdna2/build-torch-rocm714.sh            # 2–3 h on 32 cores
   uv pip install ~/wheels/rdna2/{torch,triton,torchvision}-*.whl
   python -c "import torch; print(torch.version.hip, torch.cuda.get_arch_list())"  # must show gfx1030
   ```

3. **This fork**, README §4 verbatim: build deps without torch, TheRock's own `amd_smi`, then
   `VLLM_TARGET_DEVICE=rocm PYTORCH_ROCM_ARCH=gfx1030 ROCM_PATH=/opt/rocm MAX_JOBS=$(nproc) \
   uv pip install -e . --no-build-isolation --no-deps` (~15 min), then the runtime deps.
4. Run: plain `vllm serve …`, or the tuned launcher
   `MODEL=… PLE_INT4=… tools/rdna2/serve-qwen38-flash-next.sh`.

## Verifying the driver side

```bash
modprobe --show-depends amdgpu | head -1        # which amdgpu.ko loads
cat /sys/module/amdgpu/initstate                # "live"
sudo dmesg | grep -iE 'amdgpu.*(gfx10|powerfix)'
```

If you used the DKMS powerfix package, `powerfix:` lines appear per card and `hwmon power1_max`
is writable down to 100 W; see [`../../hwconfig/dkms/README.md`](../../hwconfig/dkms/README.md).
