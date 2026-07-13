# Intel Arc ARL + LM Studio Optimization Guide

> Tested on **Intel Arc ARL (Arrow Lake)** iGPU — Ubuntu 24.04 LTS, LM Studio 0.4.19, driver `xe`

## 🏆 Results

| Metric | Before | After | Gain |
|--------|--------|-------|------|
| Generation (tg) | ~4.0–4.3 t/s | ~4.4–5.3 t/s | **+15–25%** |
| Prompt eval | ~13 t/s | ~40–47 t/s | **+200–260%** |
| `mlock` warnings | constant | none | ✅ |
| `vk::ErrorDeviceLost` crashes | 22× /day | 0 | ✅ |
| CPU governor | `powersave` | `performance` | ✅ |
| CoopMat (Xe2) | disabled | enabled | restart LM Studio |

> ⚠️ CoopMat (`GGML_VK_DISABLE_COOPMAT=0`) requires a full LM Studio restart.
> Expected additional gain: **+20–50%** on generation speed.

---

## Hardware / Software

| Component | Value |
|-----------|-------|
| GPU | Intel Arc ARL Xe2 (device ID `7d51`) |
| Driver | `xe` (kernel 6.8+) |
| Mesa | `25.x` via oibaf PPA |
| LM Studio | 0.4.19 AppImage |
| Backend | `llama.cpp-linux-x86_64-vulkan-avx2-2.25.0` |
| OS | Ubuntu 24.04 LTS |

---

## Steps

### Step 1 — Mesa Update (`step1_mesa_update.sh`)

**Why**: Ubuntu 24.04 ships Mesa 23.x which has incomplete Arc ARL support.
The oibaf PPA provides Mesa 25.x with full Xe2 Vulkan support.

```bash
sudo ./step1_mesa_update.sh
sudo reboot
```

**What it does**:
- Adds `ppa:oibaf/graphics-drivers`
- Upgrades `mesa-vulkan-drivers`, `libgl1-mesa-dri`, `mesa-libgallium` and i386 variants
- Verifies the new Mesa version after install

**Verify after reboot**:
```bash
vulkaninfo 2>/dev/null | grep -E "driverName|driverInfo|deviceName"
```

---

### Step 2 — Force `xe` Kernel Driver (`step2_xe_driver.sh`)

**Why**: Ubuntu 24.04 defaults to `i915` for Arc ARL. The `xe` driver provides
better power management, correct VRAM reporting, and improved Vulkan submit queues.

```bash
sudo ./step2_xe_driver.sh
sudo reboot
```

**What it does**:
- Adds `i915.force_probe=!7d51 xe.force_probe=7d51` to `GRUB_CMDLINE_LINUX_DEFAULT`
- Runs `update-grub`

**Verify after reboot**:
```bash
lsmod | grep xe      # should show >0 users
lsmod | grep i915    # should show 0 or very few users
```

---

### Step 3 — Vulkan + System Tuning (`step3_vulkan_tune.sh`)

Addresses all LM Studio log errors in a single automated pass.

```bash
sudo ./step3_vulkan_tune.sh
# then restart LM Studio (no full reboot needed)
```

**5 sub-steps**:

#### 3.1 — Enable Cooperative Matrix (CoopMat)
Sets `GGML_VK_DISABLE_COOPMAT=0` in `~/.local/share/applications/lmstudio.desktop`.
CoopMat accelerates matrix multiplications on Xe2 GPUs. Was incorrectly disabled by default.

#### 3.2 — Unlimited `mlock`
Adds to `/etc/security/limits.conf`:
```
arkantu  soft  memlock  unlimited
arkantu  hard  memlock  unlimited
arkantu  soft  nofile   65536
arkantu  hard  nofile   65536
```
Eliminates the constant `failed to mlock N-byte buffer` warnings.
Also applies to the running `llama-server` via `prlimit` without restart.

#### 3.3 — Kernel Memory Tuning
Writes `/etc/sysctl.d/99-llm-perf.conf`:
```
vm.swappiness = 10
vm.dirty_ratio = 20
vm.dirty_background_ratio = 5
vm.max_map_count = 1048576
```
Sets `transparent_hugepage = madvise` (persistent via systemd service).

#### 3.4 — CPU Governor → `performance`
Sets all CPU cores to `performance` governor.
Installs `cpu-performance-governor.service` for persistence across reboots.

#### 3.5 — GPU Frequency Lock (Arc ARL)
Attempts to lock GPU frequency to maximum via `rps_min_freq_mhz`.
The `xe` driver manages frequency dynamically — this is best-effort.

**Revert**:
```bash
sudo ./step3_vulkan_tune.sh --revert
```

---

### Step 4 — Custom `llama.cpp` Vulkan Backend Injection

**Why**: LM Studio's pre-packaged Vulkan backend is generic and the default CPU/AVX2 backend is extremely slow on Intel Arc. Compiling natively specifically for your machine with Vulkan yields maximum performance. (OpenVINO was discarded due to `openvino-2024.6.0` header incompatibilities with Ubuntu's bleeding edge `g++-15`).

```bash
cd ~/workspace/scripts
# Automates Vulkan dependencies (libvulkan-dev, glslang-tools, etc.) and compiles llama.cpp
./build_llama_openvino.sh
```

**What it does**:
- Installs native Vulkan development libraries.
- Compiles a highly-optimized `llama.cpp` binary targeted at Intel Arc ARL using `-DGGML_VULKAN=ON`.
- Replaces LM Studio's default backends (`avx2` and `vulkan-avx2`) with a transparent bash script (`llama-server`) that points to the newly compiled binary with the correct `LD_LIBRARY_PATH`.

**Verify**:
Simply select the default "CPU / llama.cpp" or "Vulkan" backend in LM Studio. Behind the scenes, it will transparently run the accelerated Intel Arc Vulkan build, completely bypassing the unoptimized internal engine.

---

## LM Studio Model Configuration

### Preventing `vk::ErrorDeviceLost` Crashes

Log analysis found **22 GPU crashes** in one day, all with Qwen3-14B at
`ctx=32768` + GPU KV cache offload. The iGPU's shared VRAM (~4–6 GB) cannot
sustain the KV cache for 14B models at large context lengths.

**Safe settings per model size**:

| Model | Context | GPU KV Offload | Parallel | CPU Threads |
|-------|---------|----------------|----------|-------------|
| ≤ 8B | 32768 | ON | 4 | 6 |
| 14B | **16384** | **OFF** | **2** | 6 |
| ≥ 24B | **8192** | **OFF** | **1** | 6 |

Config files saved to:
```
~/.lmstudio/.internal/user-concrete-model-default-config/
  lmstudio-community/Qwen3-14B-GGUF/Qwen3-14B-Q4_K_M.gguf.json
  lmstudio-community/Qwen3-8B-GGUF/Qwen3-8B-Q4_K_M.gguf.json
```

---

## LM Studio Plugin Fixes

### `brdcastro/maestro` — ERR_MODULE_NOT_FOUND

**Root cause**: Published plugin excludes `src/` TypeScript via `.lmsignore`,
but `dev.js` always does `import("./../src/index.ts")`.

**Fix** — create `src/index.ts` shim:
```bash
mkdir -p ~/.lmstudio/extensions/plugins/brdcastro/maestro/src
echo 'export { main } from "../dist/index.js";' \
  > ~/.lmstudio/extensions/plugins/brdcastro/maestro/src/index.ts
```

Then rebuild `production.js` with unified single-SDK entry
(avoids `_KVConfigSchematics not instance of` class mismatch):
```bash
cd ~/.lmstudio/extensions/plugins/brdcastro/maestro
# See fix_maestro_plugin.sh for full entry_unified.js + esbuild command
```

Toggle plugin off → on in LM Studio plugins panel to reload.

### `phuocnguyen90/omnimind` — Windows fallback paths

Plugin had Windows paths hardcoded as fallbacks:
- `E:\Zotero\zotero.sqlite` → `/home/$USER/Zotero/zotero.sqlite`
- `C:\Users\...\Obsidian\research` → your Obsidian vault path

Configure via the plugin's settings panel in LM Studio.

---

## Diagnostics

```bash
# Real-time tok/s
grep "tg =.*t/s" ~/.lmstudio/server-logs/$(date +%Y-%m)/$(date +%Y-%m-%d).*.log | tail -20

# GPU crashes
grep "ErrorDeviceLost" ~/.lmstudio/server-logs/$(date +%Y-%m)/$(date +%Y-%m-%d).*.log

# System state
echo "Governor:   $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor)"
echo "Swappiness: $(cat /proc/sys/vm/swappiness)"
echo "mlock:      $(ulimit -l)"
echo "THP:        $(cat /sys/kernel/mm/transparent_hugepage/enabled)"
echo "CoopMat:    $(grep -o 'GGML_VK_DISABLE_COOPMAT=[01]' ~/.local/share/applications/lmstudio.desktop)"
echo "xe users:   $(lsmod | grep '^xe ' | awk '{print $3}')"
```

---

## Known Issues & Status

| Issue | Status |
|-------|--------|
| `ErrorDeviceLost` with 14B models | ✅ Fixed — ctx 16384, KV offload off |
| `mlock` warnings | ✅ Fixed — needs re-login |
| `maestro` ERR_MODULE_NOT_FOUND | ✅ Fixed — src/index.ts shim |
| `maestro` _KVConfigSchematics mismatch | ✅ Fixed — unified SDK bundle |
| CoopMat disabled | ✅ Fixed — restart LM Studio |
| omnimind Windows paths | ✅ Fixed — set in plugin settings |

---

## References

- [Intel Arc Linux GPU Driver (xe)](https://gitlab.freedesktop.org/drm/xe/kernel)
- [oibaf Graphics Drivers PPA](https://launchpad.net/~oibaf/+archive/ubuntu/graphics-drivers)
- [llama.cpp Vulkan backend](https://github.com/ggerganov/llama.cpp/blob/master/docs/build.md#vulkan)
- [LM Studio Plugin Development](https://lmstudio.ai/docs/developer)
