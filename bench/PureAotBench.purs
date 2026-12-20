-- | Zero-FFI NIST FIPS 202 verification & 3-tier AOT benchmark driver for `Crypto.SHA3.Pure`.
-- |
-- | Uses 100% standard PureScript (`Data.Array`, `Data.Foldable`, `Data.Int.Bits`)
-- | with zero GPU APIs, zero `foreign import`, and zero pragmas.
module Crypto.SHA3.PureBench
  ( main
  , verifyNist
  , stream1M
  , batchSmall
  , batchMid
  , batchBig
  , digestBatchBig
  ) where

import Prelude

import Crypto.SHA3.Pure
  ( Digest256
  , digest256ToBytes
  , fromUtf8
  , sha3_224
  , sha3_256
  , sha3_256BatchDigest
  , sha3_256BatchWord32
  , sha3_256Digest32
  , sha3_384
  , sha3_512
  , shake128
  , shake256
  , toHex
  )
import Data.Array as A
import Data.Int.Bits (zshr, (.&.))
import Effect (Effect)
import Effect.Console (log)

check :: String -> String -> String -> Effect Boolean
check label actual expected =
  if actual == expected then do
    log ("  PASS " <> label)
    pure true
  else do
    log ("  FAIL " <> label <> "\n    got:  " <> actual <> "\n    want: " <> expected)
    pure false

-- | Verify all official NIST FIPS 202 vectors + parity between `sha3_256` and `sha3_256Digest32`.
verifyNist :: Effect Boolean
verifyNist = do
  let
    a3_200 = A.replicate 200 0xA3
    abc = fromUtf8 "abc"
    multiBlock = fromUtf8 "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"
    testSeed = 0x12345678
    seedBytes =
      [ testSeed .&. 0xFF
      , (testSeed `zshr` 8) .&. 0xFF
      , (testSeed `zshr` 16) .&. 0xFF
      , (testSeed `zshr` 24) .&. 0xFF
      ]
  ok1 <- check "SHA3-224(\"\")" (toHex (sha3_224 []))
    "6b4e03423667dbb73b6e15454f0eb1abd4597f9a1b078e3f5b5a6bc7"
  ok2 <- check "SHA3-224(\"abc\")" (toHex (sha3_224 abc))
    "e642824c3f8cf24ad09234ee7d3c766fc9a3a5168d0c94ad73b46fdf"
  ok3 <- check "SHA3-256(\"\")" (toHex (sha3_256 []))
    "a7ffc6f8bf1ed76651c14756a061d662f580ff4de43b49fa82d80a4b80f8434a"
  ok4 <- check "SHA3-256(\"abc\")" (toHex (sha3_256 abc))
    "3a985da74fe225b2045c172d6bd390bd855f086e3e9d525b46bfe24511431532"
  ok5 <- check "SHA3-256(multi-block)" (toHex (sha3_256 multiBlock))
    "41c0dba2a9d6240849100376a8235e2c82e1b9998a999e21db32dd97496d3376"
  ok6 <- check "SHA3-256(200 x 0xA3)" (toHex (sha3_256 a3_200))
    "79f38adec5c20307a98ef76e8324afbfd46cfd81b22e3973c65fa1bd9de31787"
  ok7 <- check "SHA3-384(\"\")" (toHex (sha3_384 []))
    "0c63a75b845e4f7d01107d852e4c2485c51a50aaaa94fc61995e71bbee983a2ac3713831264adb47fb6bd1e058d5f004"
  ok8 <- check "SHA3-384(\"abc\")" (toHex (sha3_384 abc))
    "ec01498288516fc926459f58e2c6ad8df9b473cb0fc08c2596da7cf0e49be4b298d88cea927ac7f539f1edf228376d25"
  ok9 <- check "SHA3-512(\"\")" (toHex (sha3_512 []))
    "a69f73cca23a9ac5c8b567dc185a756e97c982164fe25859e0d1dcc1475c80a615b2123af1f5f94c11e3e9402c3ac558f500199d95b6d3e301758586281dcd26"
  ok10 <- check "SHA3-512(\"abc\")" (toHex (sha3_512 abc))
    "b751850b1a57168a5693cd924b6b096e08f621827444f70d884f5d0240d2712e10e116e9192af3c91a7ec57647e3934057340b4cf408d5a56592f8274eec53f0"
  ok11 <- check "SHAKE128(\"\", 32)" (toHex (shake128 32 []))
    "7f9c2ba4e88f827d616045507605853ed73b8093f6efbc88eb1a6eacfa66ef26"
  ok12 <- check "SHAKE256(\"\", 64)" (toHex (shake256 64 []))
    "46b9dd2b0ba88d13233b3feb743eeb243fcd52ea62b81b82b50c27646ed5762fd75dc4ddd8c0f200cb05019d67b592f6fc821c49479ab48640292eacb3b7c4be"
  ok13 <- check "Parity sha3_256Digest32 vs sha3_256"
    (toHex (digest256ToBytes (sha3_256Digest32 testSeed)))
    (toHex (sha3_256 seedBytes))
  pure (ok1 && ok2 && ok3 && ok4 && ok5 && ok6 && ok7 && ok8 && ok9 && ok10 && ok11 && ok12 && ok13)

-- | 1 MiB sequential SHA3-256 stream (matches README 1 MiB benchmark).
stream1M :: String
stream1M = toHex (sha3_256 (A.replicate 1048576 0))

-- | Small batch (64 independent SHA3-256 hashes -> 1 CPU core).
batchSmall :: Int
batchSmall = sha3_256BatchWord32 64

-- | Medium batch (4,096 independent SHA3-256 hashes -> N CPU cores).
batchMid :: Int
batchMid = sha3_256BatchWord32 4096

-- | Large batch (262,144 independent full NIST SHA3-256 hashes -> Metal GPU).
batchBig :: Int
batchBig = sha3_256BatchWord32 262144

-- | Large full 256-bit digest batch (262,144 full 8-word digests -> RecordRangeFold GPU).
digestBatchBig :: Digest256
digestBatchBig = sha3_256BatchDigest 262144

main :: Effect Unit
main = do
  log "SHA-3 Pure (Zero-FFI) NIST FIPS 202 verification:"
  ok <- verifyNist
  log ("All NIST vectors: " <> if ok then "OK" else "FAILED")
  log ("stream/1m: " <> stream1M)
  log ("batch/small (64): " <> show batchSmall)
  log ("batch/mid (4096): " <> show batchMid)
  log ("batch/big (262144): " <> show batchBig)
  log ("digestBatch/big (262144): " <> toHex (digest256ToBytes digestBatchBig))
