# Pure Zero-FFI SHA-3 for Native AOT Backends (`purust`, `gopurs`, and Adaptive GPU)

This branch adds a **100% pure, zero-FFI, zero-`ST`** FIPS 202 implementation alongside the existing JS library so it can be compiled unchanged across JS (V8), `gopurs`, and `purust` (including automatic `1 CPU core -> N CPU cores -> Metal GPU` routing):

- [`src/Crypto/SHA3/Pure.purs`](src/Crypto/SHA3/Pure.purs): full NIST FIPS 202 (`SHA3-224`, `SHA3-256`, `SHA3-384`, `SHA3-512`, `SHAKE128`, `SHAKE256`) using a fixed 25-lane immutable record (`State25`, zero heap `Array` allocations inside the 24 Keccak rounds), plus pure fixed-input batch helpers (`sha3_256BatchWord32`, `sha3_256BatchDigest`) that match `sha3_256` bit-for-bit.
- [`bench/PureAotBench.purs`](bench/PureAotBench.purs): zero-FFI verification of all 12 official NIST FIPS 202 vectors, bit-exact parity check between `sha3_256` and `sha3_256Digest32`, 1 MiB sequential stream (`stream/1m`), and multi-scale independent batches (`64`, `4096`, `262144` hashes).

None of the existing `upstream/main` files were modified (`spago test` still passes 15/15 unchanged).

## Measured Results (Apple M4 Pro, median of 3 runs, bit-exact NIST parity)

### 1. Sequential 1 MiB SHA3-256 stream (single-core, directly comparable to README)

A single SHA-3 stream is mathematically sequential block-by-block, so all backends run on 1 CPU core.

| Implementation | FFI? | Throughput |
| :--- | :--- | ---: |
| Pure PureScript -> JS (`f4b2af4`, README baseline) | No | 0.14 MB/s |
| Pure PureScript -> WasmGC (`purs-wasm`, README) | No | ~0.96 MB/s |
| `Crypto.SHA3.Pure` -> JS (V8, this branch) | No | **4.82 MB/s** (`207.4 ms`) |
| Original `f4b2af4` verbatim -> `gopurs` (1 core, untouched) | No | **17.6 MB/s** (`56.9 ms`) |
| Node.js unrolled FFI (README) | Yes | 28.1 MB/s |
| Original `f4b2af4` verbatim -> `purust` (1 core, untouched) | No | **49.1 MB/s** (`20.4 ms`) |
| Chez Scheme unrolled FFI (README) | Yes | 50.4 MB/s |
| **`Crypto.SHA3.Pure` -> `gopurs` (1 core, `CGO_ENABLED=0`)** | **No** | **96.3 MB/s** (`10.38 ms`) |
| **`Crypto.SHA3.Pure` -> `purust` (1 core)** | **No** | **166.1 MB/s** (`6.02 ms`) |

### 2. Independent SHA3-256 batches (same binary, automatic 3-tier routing, zero GPU APIs)

When hashing independent messages (`map sha3_256Word32 (range 0 (n - 1))` or full 256-bit `map sha3_256Digest32`), the exact same compiled binary automatically selects `1 CPU core -> 14 CPU cores -> Metal GPU` at runtime (`MH/s` = million hashes/s):

| Workload (exact NIST SHA3-256) | JS (V8) | `gopurs` 3-tier (`CGO_ENABLED=0`) | `purust` 3-tier | Tier & Peak Throughput |
| :--- | ---: | ---: | ---: | :--- |
| `batch/small` (64 hashes) | 1.83 ms | 83 us | **40.2 us** | 1c CPU |
| `batch/mid` (1,024 hashes) | 24.78 ms | 350 us | **158.6 us** | 14c CPU |
| `batch/big` (262,144 hashes) | 5,895.88 ms | 6.81 ms | **3.07 ms** | Metal GPU (**85.5 MH/s**) |
| `batch/huge` (1,048,576 hashes) | ~23.6 s | 10.11 ms *(calm)* | **6.09 ms** | Metal GPU (**172.2 MH/s**) |
| `digestBatch/big` (262,144 full 256-bit) | n/a | **6.50 ms** | 7.37 ms | Metal GPU (**40.3 MH/s**) |
| `digestBatch/huge` (1,048,576 full 256-bit) | n/a | 25.91 ms | **23.68 ms** | Metal GPU (**44.3 MH/s**) |

All tiers (`JS === 1c CPU === 14c CPU === Metal GPU`) produce identical bit-for-bit checksums and match Python `hashlib.sha3_256`.

*(Note: for maximum single-stream production throughput, native C/Go/Rust crypto libraries using `uint64` + ARMv8.2-SHA3 hardware asm still hit ~1 GB/s on M4 Pro, so FFI remains the right choice there. These numbers simply measure how far 100% pure, idiomatic, zero-FFI PureScript goes today.)*

## Running

```bash
# Existing JS test suite (unchanged)
spago test

# Run pure NIST verification & multi-scale batches with gopurs (1c -> 14c -> Metal GPU)
gopurs --spago --sources "src/Crypto/SHA3/Pure.purs" --sources "bench/PureAotBench.purs" \
  --main Crypto.SHA3.PureBench -o sha3_pure && ./sha3_pure

# Or with purust (2.0.0)
purust --spago --sources "src/Crypto/SHA3/Pure.purs" --sources "bench/PureAotBench.purs" \
  --main Crypto.SHA3.PureBench -o sha3_pure && ./sha3_pure
```
