# rpow2-gpu-miner

[rpow2.com](https://rpow2.com) 的本地 SHA256 hashcash 挖矿脚本，支持 **CPU** 和 **CUDA GPU** 两种后端。GPU 模式在 RTX 4060 上实测 **~2700 MH/s**，单轮 25-bit challenge 普遍 < 0.2 秒出解。

## 工作原理

rpow2 服务端发 challenge：
- `nonce_prefix`：16 字节随机前缀（hex）
- `difficulty_bits`：当前要求的 trailing zero bits（一般是 25）

客户端要找一个 `u64` 的 `nonce`，使得：

```
SHA256(prefix || little_endian_u64(nonce)) 的末尾 trailing zero bits >= difficulty
```

找到后用 `challenge_id` + `solution_nonce` 调 `/mint` 接口铸币。

## 环境要求

| 必备 | 说明 |
| --- | --- |
| Python 3.8+ | 主脚本 |
| `httpx` 或 `urllib` | API 请求，二选一即可（脚本自动 fallback） |
| NVIDIA GPU + CUDA Toolkit | 仅 GPU 模式需要，CPU 模式可跳过 |
| Visual Studio Build Tools | 仅 Windows 下编译 CUDA 求解器需要 |

实测环境：
- Windows 10 + RTX 4060 8GB
- CUDA 12.6
- Visual Studio 2022 BuildTools

## 安装

### 1. 克隆仓库

```bash
git clone https://github.com/<your-handle>/rpow2-gpu-miner.git
cd rpow2-gpu-miner
```

### 2. 装 Python 依赖（可选）

```bash
pip install httpx
```

不装也能跑（脚本会回退到标准库的 `urllib`），但 `httpx` 稳定性更好。

### 3. 配置 cookie

浏览器打开 [rpow2.com](https://rpow2.com) 并登录，按 **F12 → Application → Cookies → api.rpow2.com**，把完整的一行 cookie 复制到 `.env`：

```
RPOW2_COOKIE='_ga=GA1.x.xxx; rpow_session=eyJ...;'
```

关键字段是 `rpow_session`，它是登录态 JWT；其他字段（`_ga` 等）可有可无。`.env` 已经在 `.gitignore`，不会被提交。

### 4.（可选）编译 GPU 求解器

只跑 CPU 可以跳过这一步。Windows 下：

```cmd
build_gpu.bat
```

脚本会自动找 vswhere → 加载 VS Build Tools 环境 → 调用 nvcc 编译 `gpu_solver.cu` 为 `gpu_solver.exe`。

> **注意**：`build_gpu.bat` 里 CUDA 路径硬编码为 `C:\Program Files\NVIDIA GPU Computing Toolkit\CUDA\v12.6`，如果你的版本不一样请自己改。GPU 架构默认 `sm_89`（RTX 40 系），其他显卡需要改 `-arch=sm_xx`：
>
> | 显卡 | compute_cap | 架构参数 |
> |---|---|---|
> | RTX 20 / GTX 16 | 7.5 | `sm_75` |
> | RTX 30 系 | 8.6 | `sm_86` |
> | RTX 40 系 | 8.9 | `sm_89` |
> | RTX 50 系 | 9.0+ | `sm_90` |
>
> 查 `nvidia-smi --query-gpu=compute_cap --format=csv` 看自己显卡的 compute capability。

## 使用

### CPU 模式（默认，单线程纯 Python）

```bash
python miner.py
```

实测速度约 **0.6 MH/s**，单轮 25-bit 需要 ~45 秒。

### GPU 模式（推荐）

```bash
python miner.py --gpu
```

实测速度约 **2700 MH/s**（RTX 4060），单轮 25-bit < 0.2 秒。

### 用环境变量切换

```bash
# Windows PowerShell
$env:RPOW2_BACKEND="gpu"; python miner.py

# Linux/Mac
RPOW2_BACKEND=gpu python miner.py
```

## 性能对比（25-bit difficulty）

| 后端 | 设备 | 单轮平均耗时 | 哈希率 |
|---|---|---|---|
| CPU（Python 纯单线程） | i9-13900K | ~45 s | 0.6 MH/s |
| GPU（CUDA） | RTX 4060 | ~0.2 s | ~2700 MH/s |

**加速约 4000 倍。**

## 文件清单

```
rpow2-gpu-miner/
├── miner.py            # 主脚本，含 CPU/GPU 调度
├── gpu_solver.cu       # CUDA SHA256 暴力求解 kernel
├── build_gpu.bat       # Windows 构建脚本（nvcc + MSVC）
├── .env.example        # cookie 配置模板
├── .gitignore
└── README.md
```

## 常见问题

### `gpu_solver.exe 未找到`
没编译 GPU 求解器。先跑 `build_gpu.bat`，或者直接 `python miner.py`（不带 `--gpu`）用 CPU 模式。

### `nvcc fatal: Cannot find compiler 'cl.exe'`
没装 VS Build Tools 或没加载环境。`build_gpu.bat` 内部会自动调用 vswhere 加载 VS dev env；如果 vswhere 找不到 VS，安装一下 [Visual Studio Build Tools](https://visualstudio.microsoft.com/visual-cpp-build-tools/) 并勾选 "Desktop development with C++"。

### `BLOCKED: outdated browser`
脚本里的 `User-Agent` 太旧。打开 `miner.py:35` 把 Chrome 版本号改到当前最新（写本文时是 Chrome 147）。

### `challenge/mint 失败: read operation timed out`
网络抖动。脚本已经配置 90 秒 timeout + 2 次重试，单轮偶发超时不影响下一轮。

### Cookie 过期
`rpow_session` 通常 30 天有效。过期后重新到浏览器 F12 复制最新 cookie 覆盖 `.env`。

## 调参

`miner.py` 里几个变量可以自己调：

```python
MAX_ROUNDS = 0      # 0 = 无限循环；调 100 跑 100 轮就退
ROUND_DELAY = 1.0   # 每轮间歇秒数；0 = 无停顿
```

CUDA kernel launch 参数在 `gpu_solver.cu` 末尾的 `main` 里：

```c
int blocks = 512;
int threads_per_block = 256;
uint64_t batch_per_thread = 32;
```

显卡更强的话可以放大 `blocks`，每秒哈希率会线性涨到一定瓶颈。

## 算法实现细节

GPU kernel 把每个 SHA256 完全展开成单 block 计算：

- 输入消息只有 24 字节（16 byte prefix + 8 byte nonce LE），加 padding 后正好填满 1 个 64-byte SHA256 block，省掉了多 block 的状态传递
- 用 `__byte_perm` 单指令完成 LE→BE 字节序转换
- trailing zeros 用 `__ffs(H[7])` 单指令求出，无需逐字节扫描
- `#pragma unroll` 全展开 64 轮主循环
- `--use_fast_math` 开启快速数学优化

每个 kernel launch 会 brute-force 约 **400 万个 nonce**（512 × 256 × 32），如果当批没出解就自增 `nonce_start` 继续下一批，主机端用 `cudaDeviceSynchronize` 同步。

找到解后用 `atomicCAS` 抢占式写回 `found_nonce`，保证只有第一个线程的解被采纳。

## 免责声明

本工具仅用于学习目的。使用前请确认 rpow2 服务条款允许自动化挖矿，并对你账户上的余额、过期 cookie、被风控等情况自行负责。
