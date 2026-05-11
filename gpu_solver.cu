// rpow2 GPU solver
// Brute-force SHA256(prefix||nonce_LE_u64) where trailing_zero_bits(digest) >= difficulty
// Usage: gpu_solver.exe <prefix_hex_32chars> <difficulty> [nonce_start]
// stdout: {"nonce":"...","hash_count":N,"elapsed_s":X,"hashrate_mhs":Y}

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <chrono>
#include <cuda_runtime.h>

__constant__ uint32_t K[64] = {
    0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
    0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
    0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
    0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
    0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
    0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
    0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
    0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2
};

__device__ __forceinline__ uint32_t rotr(uint32_t x, uint32_t n) {
    return (x >> n) | (x << (32 - n));
}

__global__ void mine_kernel(
    uint32_t pw0, uint32_t pw1, uint32_t pw2, uint32_t pw3,
    uint64_t nonce_start,
    int difficulty,
    unsigned long long* found_nonce,
    int* found_flag,
    uint64_t batch_per_thread
) {
    uint64_t tid = blockIdx.x * blockDim.x + threadIdx.x;
    uint64_t total = (uint64_t)gridDim.x * blockDim.x;

    for (uint64_t step = 0; step < batch_per_thread; step++) {
        if (*found_flag) return;
        uint64_t nonce = nonce_start + tid + step * total;

        uint32_t n_lo = (uint32_t)nonce;
        uint32_t n_hi = (uint32_t)(nonce >> 32);
        // W[4]/W[5] are big-endian u32 of LE-u64-packed nonce bytes m[16..23]
        uint32_t W4 = __byte_perm(n_lo, 0, 0x0123); // byteswap32
        uint32_t W5 = __byte_perm(n_hi, 0, 0x0123);

        uint32_t W[64];
        W[0]=pw0; W[1]=pw1; W[2]=pw2; W[3]=pw3;
        W[4]=W4; W[5]=W5;
        W[6] = 0x80000000u;     // pad byte 0x80 at message byte 24
        W[7]=0; W[8]=0; W[9]=0; W[10]=0; W[11]=0; W[12]=0; W[13]=0; W[14]=0;
        W[15] = 192;            // bit length = 24*8 = 192

        #pragma unroll
        for (int t = 16; t < 64; t++) {
            uint32_t s0 = rotr(W[t-15],7) ^ rotr(W[t-15],18) ^ (W[t-15] >> 3);
            uint32_t s1 = rotr(W[t-2],17) ^ rotr(W[t-2],19) ^ (W[t-2] >> 10);
            W[t] = s1 + W[t-7] + s0 + W[t-16];
        }

        uint32_t a=0x6a09e667, b=0xbb67ae85, c=0x3c6ef372, d=0xa54ff53a;
        uint32_t e=0x510e527f, f=0x9b05688c, g=0x1f83d9ab, h=0x5be0cd19;

        #pragma unroll
        for (int t = 0; t < 64; t++) {
            uint32_t S1 = rotr(e,6) ^ rotr(e,11) ^ rotr(e,25);
            uint32_t ch = (e & f) ^ (~e & g);
            uint32_t T1 = h + S1 + ch + K[t] + W[t];
            uint32_t S0 = rotr(a,2) ^ rotr(a,13) ^ rotr(a,22);
            uint32_t mj = (a & b) ^ (a & c) ^ (b & c);
            uint32_t T2 = S0 + mj;
            h=g; g=f; f=e; e=d+T1;
            d=c; c=b; b=a; a=T1+T2;
        }

        uint32_t H7 = 0x5be0cd19u + h;
        uint32_t H6 = 0x1f83d9abu + g;

        // digest[31] == H7 & 0xFF (LSB-side of H7).
        // Python trailing-zero-bits == LSB trailing zeros across H7,H6,...
        int tz;
        if (H7 != 0u)       tz = __ffs((int)H7) - 1;
        else if (H6 != 0u)  tz = 32 + __ffs((int)H6) - 1;
        else                tz = 64;

        if (tz >= difficulty) {
            if (atomicCAS(found_flag, 0, 1) == 0) {
                *found_nonce = (unsigned long long)nonce;
            }
            return;
        }
    }
}

static int hex_to_bytes(const char* hex, uint8_t* out, int len) {
    for (int i = 0; i < len; i++) {
        unsigned int v;
        if (sscanf(hex + i*2, "%2x", &v) != 1) return -1;
        out[i] = (uint8_t)v;
    }
    return 0;
}

#define CUDA_CHECK(x) do { cudaError_t _e = (x); if (_e != cudaSuccess) { \
    fprintf(stderr, "cuda error: %s\n", cudaGetErrorString(_e)); return 2; } } while (0)

int main(int argc, char** argv) {
    if (argc < 3) {
        fprintf(stderr, "usage: %s <prefix_hex_32chars> <difficulty> [nonce_start]\n", argv[0]);
        return 1;
    }
    const char* prefix_hex = argv[1];
    int difficulty = atoi(argv[2]);
    uint64_t nonce_start = (argc > 3) ? strtoull(argv[3], NULL, 10) : 0ULL;

    if (strlen(prefix_hex) != 32) {
        fprintf(stderr, "prefix must be 32 hex chars (16 bytes), got %zu\n", strlen(prefix_hex));
        return 1;
    }
    uint8_t prefix[16];
    if (hex_to_bytes(prefix_hex, prefix, 16) != 0) { fprintf(stderr, "invalid hex\n"); return 1; }

    uint32_t pw[4];
    for (int i = 0; i < 4; i++) {
        pw[i] = ((uint32_t)prefix[i*4]   << 24) |
                ((uint32_t)prefix[i*4+1] << 16) |
                ((uint32_t)prefix[i*4+2] << 8 ) |
                ((uint32_t)prefix[i*4+3]      );
    }

    unsigned long long* d_nonce;
    int* d_flag;
    CUDA_CHECK(cudaMalloc(&d_nonce, sizeof(*d_nonce)));
    CUDA_CHECK(cudaMalloc(&d_flag,  sizeof(*d_flag)));

    int blocks = 512;
    int threads_per_block = 256;
    uint64_t batch_per_thread = 32;
    uint64_t per_launch = (uint64_t)blocks * threads_per_block * batch_per_thread;

    uint64_t current = nonce_start;
    uint64_t total_hashed = 0;
    int found = 0;
    unsigned long long result = 0;
    auto t0 = std::chrono::high_resolution_clock::now();
    auto last_report = t0;

    while (!found) {
        CUDA_CHECK(cudaMemset(d_flag, 0, sizeof(*d_flag)));
        mine_kernel<<<blocks, threads_per_block>>>(
            pw[0], pw[1], pw[2], pw[3],
            current, difficulty, d_nonce, d_flag, batch_per_thread);
        CUDA_CHECK(cudaDeviceSynchronize());

        CUDA_CHECK(cudaMemcpy(&found, d_flag, sizeof(found), cudaMemcpyDeviceToHost));
        total_hashed += per_launch;
        if (found) {
            CUDA_CHECK(cudaMemcpy(&result, d_nonce, sizeof(result), cudaMemcpyDeviceToHost));
            break;
        }
        current += per_launch;

        auto now = std::chrono::high_resolution_clock::now();
        double since_report = std::chrono::duration<double>(now - last_report).count();
        if (since_report >= 1.0) {
            double elapsed = std::chrono::duration<double>(now - t0).count();
            fprintf(stderr, "  GPU: %.0fM hashes | %.1f MH/s | %.1fs\n",
                    total_hashed / 1e6, total_hashed / elapsed / 1e6, elapsed);
            last_report = now;
        }
    }

    auto t1 = std::chrono::high_resolution_clock::now();
    double dt = std::chrono::duration<double>(t1 - t0).count();

    printf("{\"nonce\":\"%llu\",\"hash_count\":%llu,\"elapsed_s\":%.3f,\"hashrate_mhs\":%.2f}\n",
           result, (unsigned long long)total_hashed, dt, total_hashed / dt / 1e6);

    cudaFree(d_nonce);
    cudaFree(d_flag);
    return 0;
}
