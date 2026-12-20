-- | Pure, zero-FFI SHA-3 (FIPS 202) implementation with a fixed 25-lane record state.
-- |
-- | Keeps the entire Keccak-f[1600] state in plain immutable PureScript records
-- | (`State25`, 25 `{ hi, lo }` lanes, zero intermediate `Array` allocations per round
-- | and zero `ST`/mutable state), so AOT backends (`purust`, `gopurs`) keep the state
-- | unboxed on the stack/registers on 1 core and can route independent batch hashes
-- | automatically across `1 CPU core -> N CPU cores -> GPU`.
-- |
-- | Bit-for-bit compliant with NIST FIPS 202:
-- |   SHA3-224, SHA3-256, SHA3-384, SHA3-512, SHAKE128, SHAKE256.
module Crypto.SHA3.Pure
  ( Bytes
  , Lane
  , State25
  , Digest256
  , zeroLane
  , zeroState
  , keccakF1600
  , sponge
  , sha3_224
  , sha3_256
  , sha3_384
  , sha3_512
  , shake128
  , shake256
  , sha3_256Word32
  , sha3_256Digest32
  , sha3_256BatchWord32
  , sha3_256BatchDigest
  , xorDigest256
  , zeroDigest256
  , digest256ToBytes
  , toHex
  , fromUtf8
  ) where

import Prelude

import Data.Array as A
import Data.Array ((!!))
import Data.Enum (fromEnum)
import Data.Foldable (foldl)
import Data.Int.Bits (complement, shl, xor, zshr, (.&.), (.|.))
import Data.Maybe (fromMaybe)
import Data.String.CodeUnits as SCU

-------------------------------------------------------------------------------
-- Types
-------------------------------------------------------------------------------

-- | A byte array (each `Int` is in `0..255`).
type Bytes = Array Int

-- | A 64-bit Keccak lane split into two 32-bit signed halves (`lo` = bits 0..31, `hi` = bits 32..63).
type Lane = { hi :: Int, lo :: Int }

-- | The full 1600-bit Keccak state as 25 named lanes `lXY` (`x` in `0..4`, `y` in `0..4`).
-- | Linear lane index is `x + 5 * y`.
type State25 =
  { l00 :: Lane, l10 :: Lane, l20 :: Lane, l30 :: Lane, l40 :: Lane
  , l01 :: Lane, l11 :: Lane, l21 :: Lane, l31 :: Lane, l41 :: Lane
  , l02 :: Lane, l12 :: Lane, l22 :: Lane, l32 :: Lane, l42 :: Lane
  , l03 :: Lane, l13 :: Lane, l23 :: Lane, l33 :: Lane, l43 :: Lane
  , l04 :: Lane, l14 :: Lane, l24 :: Lane, l34 :: Lane, l44 :: Lane
  }

-- | A 256-bit SHA3-256 digest packed as 8 little-endian 32-bit words (`w0..w7`).
type Digest256 =
  { w0 :: Int, w1 :: Int, w2 :: Int, w3 :: Int
  , w4 :: Int, w5 :: Int, w6 :: Int, w7 :: Int
  }

zeroLane :: Lane
zeroLane = { hi: 0, lo: 0 }

zeroState :: State25
zeroState =
  { l00: zeroLane, l10: zeroLane, l20: zeroLane, l30: zeroLane, l40: zeroLane
  , l01: zeroLane, l11: zeroLane, l21: zeroLane, l31: zeroLane, l41: zeroLane
  , l02: zeroLane, l12: zeroLane, l22: zeroLane, l32: zeroLane, l42: zeroLane
  , l03: zeroLane, l13: zeroLane, l23: zeroLane, l33: zeroLane, l43: zeroLane
  , l04: zeroLane, l14: zeroLane, l24: zeroLane, l34: zeroLane, l44: zeroLane
  }

zeroDigest256 :: Digest256
zeroDigest256 = { w0: 0, w1: 0, w2: 0, w3: 0, w4: 0, w5: 0, w6: 0, w7: 0 }

xorDigest256 :: Digest256 -> Digest256 -> Digest256
xorDigest256 a b =
  { w0: xor a.w0 b.w0
  , w1: xor a.w1 b.w1
  , w2: xor a.w2 b.w2
  , w3: xor a.w3 b.w3
  , w4: xor a.w4 b.w4
  , w5: xor a.w5 b.w5
  , w6: xor a.w6 b.w6
  , w7: xor a.w7 b.w7
  }

-------------------------------------------------------------------------------
-- Lane Operations
-------------------------------------------------------------------------------

xorL :: Lane -> Lane -> Lane
xorL a b = { hi: xor a.hi b.hi, lo: xor a.lo b.lo }

xor5 :: Lane -> Lane -> Lane -> Lane -> Lane -> Lane
xor5 a b c d e =
  { hi: xor (xor (xor (xor a.hi b.hi) c.hi) d.hi) e.hi
  , lo: xor (xor (xor (xor a.lo b.lo) c.lo) d.lo) e.lo
  }

chiL :: Lane -> Lane -> Lane -> Lane
chiL a b c =
  { hi: xor a.hi (complement b.hi .&. c.hi)
  , lo: xor a.lo (complement b.lo .&. c.lo)
  }

-- | Left-rotate a 64-bit lane by `1 <= n < 32`.
rotLo :: Lane -> Int -> Lane
rotLo a n =
  let inv = 32 - n
  in { hi: (a.hi `shl` n) .|. (a.lo `zshr` inv)
     , lo: (a.lo `shl` n) .|. (a.hi `zshr` inv)
     }

-- | Left-rotate a 64-bit lane by `32 < n < 64` (parameterized by `m = n - 32`).
rotHi :: Lane -> Int -> Lane
rotHi a m =
  let inv = 32 - m
  in { hi: (a.lo `shl` m) .|. (a.hi `zshr` inv)
     , lo: (a.hi `shl` m) .|. (a.lo `zshr` inv)
     }

-------------------------------------------------------------------------------
-- Round Constants (FIPS 202 Section 3.2.5)
-------------------------------------------------------------------------------

b31 :: Int
b31 = 1 `shl` 31

rcLo :: Int -> Int
rcLo r = case r of
  0 -> 0x00000001
  1 -> 0x00008082
  2 -> 0x0000808A
  3 -> b31 .|. 0x8000
  4 -> 0x0000808B
  5 -> b31 .|. 0x0001
  6 -> b31 .|. 0x8081
  7 -> 0x00008009
  8 -> 0x0000008A
  9 -> 0x00000088
  10 -> b31 .|. 0x8009
  11 -> b31 .|. 0x000A
  12 -> b31 .|. 0x808B
  13 -> 0x0000008B
  14 -> 0x00008089
  15 -> 0x00008003
  16 -> 0x00008002
  17 -> 0x00000080
  18 -> 0x0000800A
  19 -> b31 .|. 0x000A
  20 -> b31 .|. 0x8081
  21 -> 0x00008080
  22 -> b31 .|. 0x0001
  _ -> b31 .|. 0x8008

rcHi :: Int -> Int
rcHi r = case r of
  2 -> b31
  3 -> b31
  6 -> b31
  7 -> b31
  13 -> b31
  14 -> b31
  15 -> b31
  16 -> b31
  17 -> b31
  19 -> b31
  20 -> b31
  21 -> b31
  23 -> b31
  _ -> 0

-------------------------------------------------------------------------------
-- Keccak-f[1600] Permutation (24 rounds: theta -> rho/pi -> chi -> iota)
-------------------------------------------------------------------------------

keccakRound :: Int -> State25 -> State25
keccakRound r s =
  let
    -- Theta: column parities C[x] and D[x] = C[x-1] xor rotL(C[x+1], 1)
    c0 = xor5 s.l00 s.l01 s.l02 s.l03 s.l04
    c1 = xor5 s.l10 s.l11 s.l12 s.l13 s.l14
    c2 = xor5 s.l20 s.l21 s.l22 s.l23 s.l24
    c3 = xor5 s.l30 s.l31 s.l32 s.l33 s.l34
    c4 = xor5 s.l40 s.l41 s.l42 s.l43 s.l44

    d0 = xorL c4 (rotLo c1 1)
    d1 = xorL c0 (rotLo c2 1)
    d2 = xorL c1 (rotLo c3 1)
    d3 = xorL c2 (rotLo c4 1)
    d4 = xorL c3 (rotLo c0 1)

    t00 = xorL s.l00 d0
    t10 = xorL s.l10 d1
    t20 = xorL s.l20 d2
    t30 = xorL s.l30 d3
    t40 = xorL s.l40 d4

    t01 = xorL s.l01 d0
    t11 = xorL s.l11 d1
    t21 = xorL s.l21 d2
    t31 = xorL s.l31 d3
    t41 = xorL s.l41 d4

    t02 = xorL s.l02 d0
    t12 = xorL s.l12 d1
    t22 = xorL s.l22 d2
    t32 = xorL s.l32 d3
    t42 = xorL s.l42 d4

    t03 = xorL s.l03 d0
    t13 = xorL s.l13 d1
    t23 = xorL s.l23 d2
    t33 = xorL s.l33 d3
    t43 = xorL s.l43 d4

    t04 = xorL s.l04 d0
    t14 = xorL s.l14 d1
    t24 = xorL s.l24 d2
    t34 = xorL s.l34 d3
    t44 = xorL s.l44 d4

    -- Rho + Pi: B[y, (2x + 3y) mod 5] = rotL(T[x, y], r[x, y])
    b00 = t00
    b10 = rotHi t11 12 -- rot 44
    b20 = rotHi t22 11 -- rot 43
    b30 = rotLo t33 21 -- rot 21
    b40 = rotLo t44 14 -- rot 14

    b01 = rotLo t30 28 -- rot 28
    b11 = rotLo t41 20 -- rot 20
    b21 = rotLo t02 3  -- rot 3
    b31v = rotHi t13 13 -- rot 45
    b41 = rotHi t24 29 -- rot 61

    b02 = rotLo t10 1  -- rot 1
    b12 = rotLo t21 6  -- rot 6
    b22 = rotLo t32 25 -- rot 25
    b32 = rotLo t43 8  -- rot 8
    b42 = rotLo t04 18 -- rot 18

    b03 = rotLo t40 27 -- rot 27
    b13 = rotHi t01 4  -- rot 36
    b23 = rotLo t12 10 -- rot 10
    b33 = rotLo t23 15 -- rot 15
    b43 = rotHi t34 24 -- rot 56

    b04 = rotHi t20 30 -- rot 62
    b14 = rotHi t31 23 -- rot 55
    b24 = rotHi t42 7  -- rot 39
    b34 = rotHi t03 9  -- rot 41
    b44 = rotLo t14 2  -- rot 2

    -- Chi + Iota (lane 0,0 XORs the round constant)
    a00 = chiL b00 b10 b20
    i00 = { hi: xor a00.hi (rcHi r), lo: xor a00.lo (rcLo r) }
  in
    { l00: i00,             l10: chiL b10 b20 b30, l20: chiL b20 b30 b40, l30: chiL b30 b40 b00, l40: chiL b40 b00 b10
    , l01: chiL b01 b11 b21, l11: chiL b11 b21 b31v, l21: chiL b21 b31v b41, l31: chiL b31v b41 b01, l41: chiL b41 b01 b11
    , l02: chiL b02 b12 b22, l12: chiL b12 b22 b32, l22: chiL b22 b32 b42, l32: chiL b32 b42 b02, l42: chiL b42 b02 b12
    , l03: chiL b03 b13 b23, l13: chiL b13 b23 b33, l23: chiL b23 b33 b43, l33: chiL b33 b43 b03, l43: chiL b43 b03 b13
    , l04: chiL b04 b14 b24, l14: chiL b14 b24 b34, l24: chiL b24 b34 b44, l34: chiL b34 b44 b04, l44: chiL b44 b04 b14
    }

-- | Full 24-round Keccak-f[1600] permutation.
keccakF1600 :: State25 -> State25
keccakF1600 s0 = go 0 s0
  where
  go r s
    | r >= 24 = s
    | otherwise = go (r + 1) (keccakRound r s)

-------------------------------------------------------------------------------
-- Zero-Allocation Sponge Absorption & Squeezing over `Array Int`
-------------------------------------------------------------------------------

laneFromBytes :: Bytes -> Int -> Lane
laneFromBytes bs off =
  let
    b i = fromMaybe 0 (bs !! (off + i))
  in
    { lo: b 0 .|. (b 1 `shl` 8) .|. (b 2 `shl` 16) .|. (b 3 `shl` 24)
    , hi: b 4 .|. (b 5 `shl` 8) .|. (b 6 `shl` 16) .|. (b 7 `shl` 24)
    }

-- | Read a byte from the final padded block without allocating a padded copy.
paddedByteAt :: Bytes -> Int -> Int -> Int -> Int -> Int -> Int
paddedByteAt bs msgLen blockOff rateBytes domainSep j =
  let
    pos = blockOff + j
    raw =
      if pos < msgLen then fromMaybe 0 (bs !! pos)
      else if pos == msgLen then domainSep
      else 0
  in
    if j == rateBytes - 1 then raw .|. 0x80 else raw

paddedLane :: Bytes -> Int -> Int -> Int -> Int -> Int -> Lane
paddedLane bs msgLen blockOff rateBytes domainSep laneIdx =
  let
    j0 = laneIdx * 8
    b k = paddedByteAt bs msgLen blockOff rateBytes domainSep (j0 + k)
  in
    { lo: b 0 .|. (b 1 `shl` 8) .|. (b 2 `shl` 16) .|. (b 3 `shl` 24)
    , hi: b 4 .|. (b 5 `shl` 8) .|. (b 6 `shl` 16) .|. (b 7 `shl` 24)
    }

absorbFullBlock :: Int -> Bytes -> Int -> State25 -> State25
absorbFullBlock numLanes bs off s =
  let
    mix idx cur = if idx < numLanes then xorL cur (laneFromBytes bs (off + idx * 8)) else cur
  in
    { l00: mix 0 s.l00,  l10: mix 1 s.l10,  l20: mix 2 s.l20,  l30: mix 3 s.l30,  l40: mix 4 s.l40
    , l01: mix 5 s.l01,  l11: mix 6 s.l11,  l21: mix 7 s.l21,  l31: mix 8 s.l31,  l41: mix 9 s.l41
    , l02: mix 10 s.l02, l12: mix 11 s.l12, l22: mix 12 s.l22, l32: mix 13 s.l32, l42: mix 14 s.l42
    , l03: mix 15 s.l03, l13: mix 16 s.l13, l23: mix 17 s.l23, l33: mix 18 s.l33, l43: mix 19 s.l43
    , l04: mix 20 s.l04, l14: s.l14,        l24: s.l24,        l34: s.l34,        l44: s.l44
    }

absorbFinalBlock :: Int -> Int -> Int -> Bytes -> Int -> Int -> State25 -> State25
absorbFinalBlock numLanes rateBytes domainSep bs msgLen off s =
  let
    mix idx cur =
      if idx < numLanes then xorL cur (paddedLane bs msgLen off rateBytes domainSep idx)
      else cur
  in
    { l00: mix 0 s.l00,  l10: mix 1 s.l10,  l20: mix 2 s.l20,  l30: mix 3 s.l30,  l40: mix 4 s.l40
    , l01: mix 5 s.l01,  l11: mix 6 s.l11,  l21: mix 7 s.l21,  l31: mix 8 s.l31,  l41: mix 9 s.l41
    , l02: mix 10 s.l02, l12: mix 11 s.l12, l22: mix 12 s.l22, l32: mix 13 s.l32, l42: mix 14 s.l42
    , l03: mix 15 s.l03, l13: mix 16 s.l13, l23: mix 17 s.l23, l33: mix 18 s.l33, l43: mix 19 s.l43
    , l04: mix 20 s.l04, l14: s.l14,        l24: s.l24,        l34: s.l34,        l44: s.l44
    }

laneAt :: State25 -> Int -> Lane
laneAt s idx = case idx of
  0 -> s.l00
  1 -> s.l10
  2 -> s.l20
  3 -> s.l30
  4 -> s.l40
  5 -> s.l01
  6 -> s.l11
  7 -> s.l21
  8 -> s.l31
  9 -> s.l41
  10 -> s.l02
  11 -> s.l12
  12 -> s.l22
  13 -> s.l32
  14 -> s.l42
  15 -> s.l03
  16 -> s.l13
  17 -> s.l23
  18 -> s.l33
  19 -> s.l43
  20 -> s.l04
  21 -> s.l14
  22 -> s.l24
  23 -> s.l34
  _ -> s.l44

byteFromState :: State25 -> Int -> Int
byteFromState s byteIdx =
  let
    lane = laneAt s (byteIdx `zshr` 3)
    inLane = byteIdx .&. 7
  in
    if inLane < 4 then (lane.lo `zshr` (inLane * 8)) .&. 0xFF
    else (lane.hi `zshr` ((inLane - 4) * 8)) .&. 0xFF

-- | Full FIPS 202 sponge construction (absorb + pad10*1 + squeeze).
sponge :: Int -> Int -> Int -> Bytes -> Bytes
sponge rateBytes domainSep outBytes bs =
  let
    msgLen = A.length bs
    numLanes = rateBytes `zshr` 3

    absorbAll off st
      | off + rateBytes <= msgLen =
          absorbAll (off + rateBytes) (keccakF1600 (absorbFullBlock numLanes bs off st))
      | otherwise =
          keccakF1600 (absorbFinalBlock numLanes rateBytes domainSep bs msgLen off st)

    squeezed0 = absorbAll 0 zeroState

    squeezeAll rem st acc
      | rem <= 0 = acc
      | otherwise =
          let
            takeN = min rem rateBytes
            chunk = map (\j -> byteFromState st j) (A.range 0 (takeN - 1))
            nextAcc = acc <> chunk
          in
            if rem <= rateBytes then nextAcc
            else squeezeAll (rem - takeN) (keccakF1600 st) nextAcc
  in
    squeezeAll outBytes squeezed0 []

-------------------------------------------------------------------------------
-- Public NIST FIPS 202 Functions
-------------------------------------------------------------------------------

sha3_224 :: Bytes -> Bytes
sha3_224 = sponge 144 0x06 28

sha3_256 :: Bytes -> Bytes
sha3_256 = sponge 136 0x06 32

sha3_384 :: Bytes -> Bytes
sha3_384 = sponge 104 0x06 48

sha3_512 :: Bytes -> Bytes
sha3_512 = sponge 72 0x06 64

shake128 :: Int -> Bytes -> Bytes
shake128 outBytes = sponge 168 0x1F outBytes

shake256 :: Int -> Bytes -> Bytes
shake256 outBytes = sponge 136 0x1F outBytes

-------------------------------------------------------------------------------
-- Fixed-Input Pure Batch Helpers (100% Bit-Exact SHA3-256, GPU/3-Tier Eligible)
-------------------------------------------------------------------------------

-- | Exact NIST FIPS 202 SHA3-256 of the 4 little-endian bytes of `x`.
-- | Matches `sha3_256 [x .&. 0xFF, (x `zshr` 8) .&. 0xFF, (x `zshr` 16) .&. 0xFF, (x `zshr` 24) .&. 0xFF]`
-- | bit-for-bit, with zero heap allocations inside Keccak-f[1600].
sha3_256Digest32 :: Int -> Digest256
sha3_256Digest32 x =
  let
    -- Rate = 136 bytes (lanes 0..16).
    -- Bytes 0..3 = x (l00.lo), byte 4 = 0x06 domain separator (l00.hi),
    -- byte 135 = 0x80 final pad bit (MSB of lane 16 = l13.hi = b31).
    initSt =
      { l00: { lo: x, hi: 0x06 }, l10: zeroLane, l20: zeroLane, l30: zeroLane, l40: zeroLane
      , l01: zeroLane,            l11: zeroLane, l21: zeroLane, l31: zeroLane, l41: zeroLane
      , l02: zeroLane,            l12: zeroLane, l22: zeroLane, l32: zeroLane, l42: zeroLane
      , l03: zeroLane,            l13: { lo: 0, hi: b31 }, l23: zeroLane, l33: zeroLane, l43: zeroLane
      , l04: zeroLane,            l14: zeroLane, l24: zeroLane, l34: zeroLane, l44: zeroLane
      }
    fin = keccakF1600 initSt
  in
    { w0: fin.l00.lo, w1: fin.l00.hi
    , w2: fin.l10.lo, w3: fin.l10.hi
    , w4: fin.l20.lo, w5: fin.l20.hi
    , w6: fin.l30.lo, w7: fin.l30.hi
    }

-- | XOR-folded 32-bit fingerprint of the exact NIST SHA3-256 digest of `x`'s 4 LE bytes.
-- | Useful as a compact `Int -> Int` kernel for `Data.Array.map` / `foldl` 3-tier pipelines.
sha3_256Word32 :: Int -> Int
sha3_256Word32 x =
  let d = sha3_256Digest32 x
  in xor (xor (xor d.w0 d.w1) (xor d.w2 d.w3)) (xor (xor d.w4 d.w5) (xor d.w6 d.w7))

-- | Hash `n` independent 4-byte messages (`0 .. n-1`) with full NIST SHA3-256 and
-- | XOR-combine their 32-bit fingerprints (`1c -> Nc CPU -> Metal GPU`).
sha3_256BatchWord32 :: Int -> Int
sha3_256BatchWord32 n =
  if n <= 0 then 0
  else foldl xor 0 (map sha3_256Word32 (A.range 0 (n - 1)))

-- | Hash `n` independent 4-byte messages (`0 .. n-1`) with full NIST SHA3-256 and
-- | XOR-combine all 256 bits of their digests (`1c -> Nc CPU -> Metal GPU`).
sha3_256BatchDigest :: Int -> Digest256
sha3_256BatchDigest n =
  if n <= 0 then zeroDigest256
  else foldl xorDigest256 zeroDigest256 (map sha3_256Digest32 (A.range 0 (n - 1)))

-- | Expand a packed `Digest256` to 32 bytes in little-endian order.
digest256ToBytes :: Digest256 -> Bytes
digest256ToBytes d =
  wordBytes d.w0 <> wordBytes d.w1 <> wordBytes d.w2 <> wordBytes d.w3
    <> wordBytes d.w4 <> wordBytes d.w5 <> wordBytes d.w6 <> wordBytes d.w7
  where
  wordBytes w =
    [ w .&. 0xFF
    , (w `zshr` 8) .&. 0xFF
    , (w `zshr` 16) .&. 0xFF
    , (w `zshr` 24) .&. 0xFF
    ]

-------------------------------------------------------------------------------
-- Hex & UTF-8 Helpers (Pure, Zero-FFI)
-------------------------------------------------------------------------------

hexDigit :: Int -> String
hexDigit n = case n of
  0 -> "0"
  1 -> "1"
  2 -> "2"
  3 -> "3"
  4 -> "4"
  5 -> "5"
  6 -> "6"
  7 -> "7"
  8 -> "8"
  9 -> "9"
  10 -> "a"
  11 -> "b"
  12 -> "c"
  13 -> "d"
  14 -> "e"
  _ -> "f"

toHex :: Bytes -> String
toHex bs = A.foldl (\acc b -> acc <> hexDigit ((b `zshr` 4) .&. 0xF) <> hexDigit (b .&. 0xF)) "" bs

fromUtf8 :: String -> Bytes
fromUtf8 str = A.concatMap encodeCodeUnit (SCU.toCharArray str)
  where
  encodeCodeUnit ch =
    let c = fromEnum ch
    in
      if c < 0x80 then [ c ]
      else if c < 0x800 then [ 0xC0 .|. (c `zshr` 6), 0x80 .|. (c .&. 0x3F) ]
      else [ 0xE0 .|. (c `zshr` 12), 0x80 .|. ((c `zshr` 6) .&. 0x3F), 0x80 .|. (c .&. 0x3F) ]
