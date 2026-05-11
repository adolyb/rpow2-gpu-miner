#!/usr/bin/env python3
"""
rpow2.com 本地挖矿脚本

协议: POST /challenge → SHA256 hashcash → POST /mint
用法: 创建 .env 写 RPOW2_COOKIE=<cookie>，然后 python miner.py
"""
import hashlib, struct, time, os, sys, json, subprocess

if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(encoding="utf-8")
    sys.stderr.reconfigure(encoding="utf-8")

try:
    import httpx
except ImportError:
    httpx = None
    import urllib.request, urllib.error

API_BASE = "https://api.rpow2.com"
SESSION_COOKIE = ""
MAX_ROUNDS = 0   # 0=无限
ROUND_DELAY = 1.0

# 后端：cpu | gpu。命令行 --gpu / --cpu 覆盖，或环境变量 RPOW2_BACKEND
BACKEND = "gpu" if "--gpu" in sys.argv else ("cpu" if "--cpu" in sys.argv else os.environ.get("RPOW2_BACKEND", "cpu"))
GPU_SOLVER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "gpu_solver.exe")

# 从 .env 加载 cookie
_env = os.path.join(os.path.dirname(os.path.abspath(__file__)), ".env")
if os.path.exists(_env):
    for _line in open(_env, encoding="utf-8"):
        if _line.strip().startswith("RPOW2_COOKIE="):
            SESSION_COOKIE = _line.strip().split("=", 1)[1].strip().strip("'\"")

def _headers():
    return {"Cookie": SESSION_COOKIE, "Content-Type": "application/json",
            "Origin": "https://rpow2.com", "Referer": "https://rpow2.com/",
            "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/147.0.0.0 Safari/537.36"}

def api(method, path, body=None, timeout=90, retries=2):
    url = API_BASE + path; h = _headers()
    last_err = None
    for attempt in range(retries + 1):
        try:
            if httpx:
                with httpx.Client(timeout=timeout) as c:
                    r = c.get(url, headers=h) if method == "GET" else c.post(url, headers=h, json=body or {})
                    return None if r.status_code == 204 else (r.raise_for_status(), r.json())[1]
            else:
                data = json.dumps(body or {}).encode() if method == "POST" else None
                req = urllib.request.Request(url, data=data, headers=h, method=method)
                with urllib.request.urlopen(req, timeout=timeout) as resp:
                    return None if resp.status == 204 else json.loads(resp.read())
        except Exception as e:
            last_err = e
            if attempt < retries:
                time.sleep(1.5 * (attempt + 1))
                continue
            raise

def trailing_zero_bits(digest: bytes) -> int:
    """count trailing zero bits from last byte backward"""
    count = 0
    for i in range(len(digest) - 1, -1, -1):
        b = digest[i]
        if b == 0: count += 8; continue
        c = 0
        while not (b & (1 << c)): c += 1
        return count + c
    return count

def mine_cpu(prefix_hex: str, difficulty: int) -> tuple[int, int]:
    """brute-force SHA256 hashcash on CPU, returns (nonce, hash_count)"""
    prefix = bytes.fromhex(prefix_hex)
    nonce = 0; t0 = time.time(); last_t = t0
    while True:
        data = prefix + struct.pack("<Q", nonce)
        if trailing_zero_bits(hashlib.sha256(data).digest()) >= difficulty:
            return nonce, nonce + 1
        nonce += 1
        if nonce & 0xFFFF == 0:
            now = time.time()
            if now - last_t > 2:
                print(f"  ... {nonce:,} hashes | {nonce/(now-t0)/1e6:.2f} MH/s | {now-t0:.0f}s", end="\r")
                last_t = now

def mine_gpu(prefix_hex: str, difficulty: int) -> tuple[int, int]:
    """delegate to CUDA gpu_solver.exe, returns (nonce, hash_count)"""
    if not os.path.exists(GPU_SOLVER):
        raise RuntimeError(f"gpu_solver.exe 未找到: {GPU_SOLVER}\n  先跑 build_gpu.bat 编译")
    proc = subprocess.Popen(
        [GPU_SOLVER, prefix_hex, str(difficulty), "0"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, encoding="utf-8")
    last_stderr = ""
    # 实时转发 stderr 进度，stdout 保留最后一行 JSON
    for line in proc.stderr:
        line = line.rstrip()
        if line:
            print(f"  {line}", end="\r")
            last_stderr = line
    out, _ = proc.communicate()
    if proc.returncode != 0:
        raise RuntimeError(f"gpu_solver 失败 (exit={proc.returncode}): {last_stderr or out}")
    result = json.loads(out.strip().splitlines()[-1])
    return int(result["nonce"]), int(result["hash_count"])

def mine(prefix_hex: str, difficulty: int) -> tuple[int, int]:
    return mine_gpu(prefix_hex, difficulty) if BACKEND == "gpu" else mine_cpu(prefix_hex, difficulty)

def run_round(n):
    print(f"\n{'='*50}\n[Round {n}] 请求 challenge...")
    try:
        ch = api("POST", "/challenge")
    except Exception as e:
        print(f"  ❌ challenge 失败: {e}"); return False
    cid, prefix, diff = ch["challenge_id"], ch["nonce_prefix"], ch["difficulty_bits"]
    print(f"  id={cid}  prefix={prefix}  difficulty={diff} bits")
    t0 = time.time()
    sol, cnt = mine(prefix, diff)
    dt = time.time() - t0
    print(f"  ✅ nonce={sol} ({cnt:,} hashes, {dt:.1f}s, {cnt/dt/1e6:.2f} MH/s)")
    try:
        r = api("POST", "/mint", {"challenge_id": cid, "solution_nonce": str(sol)})
        tid = r.get("token", {}).get("id", "?")
        print(f"  ✅ 铸币成功! token={tid}")
        return True
    except Exception as e:
        print(f"  ❌ mint 失败: {e}"); return False

def main():
    if not SESSION_COOKIE:
        print("❌ 未配置 cookie!\n  创建 .env 写: RPOW2_COOKIE=<你的cookie>"); sys.exit(1)
    print(f"rpow2 本地挖矿脚本 (backend={BACKEND})\n")
    try:
        me = api("GET", "/me")
        bal = int(me.get('balance_base_units', 0))
        print(f"✅ 已登录: {me.get('email','?')}  余额: {bal/100:.2f} RPOW")
    except Exception as e:
        print(f"❌ 登录失败: {e}\n  检查 cookie 是否正确/过期"); sys.exit(1)
    rnd = 0; ok = 0
    while True:
        rnd += 1
        if MAX_ROUNDS > 0 and rnd > MAX_ROUNDS: break
        if run_round(rnd): ok += 1
        print(f"  [统计] {ok}/{rnd} 成功")
        if ROUND_DELAY > 0: time.sleep(ROUND_DELAY)
    try:
        me = api("GET", "/me")
        print(f"\n最终余额: {int(me.get('balance_base_units',0))/100:.2f} RPOW")
    except: pass
    print(f"总计: {ok}/{rnd} 轮成功")

if __name__ == "__main__":
    main()
