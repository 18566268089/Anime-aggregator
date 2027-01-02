from __future__ import annotations

import hashlib
import io
import math
from typing import Optional

import numpy as np
from PIL import Image

# Precomputed 32x32 DCT-II orthonormal transform matrix (fast, zero scipy dependency)
_N = 32
_DCT_MATRIX = np.zeros((_N, _N), dtype=np.float32)
for _k in range(_N):
    _scale = math.sqrt(1.0 / _N) if _k == 0 else math.sqrt(2.0 / _N)
    for _n in range(_N):
        _DCT_MATRIX[_k, _n] = _scale * math.cos(math.pi * (2 * _n + 1) * _k / (2 * _N))


def compute_phash_hex(image_bytes: bytes) -> Optional[str]:
    """
    Computes a 64-bit perceptual hash (DCT pHash) as a 16-character lowercase hex string.
    Robust against recompression, resizing, and mild color/format differences across Booru/Pixiv/X.
    """
    if not image_bytes:
        return None
    try:
        with Image.open(io.BytesIO(image_bytes)) as img:
            if getattr(img, "is_animated", False):
                img.seek(0)
            gray = img.convert("L").resize((_N, _N), Image.Resampling.LANCZOS)
            pixels = np.asarray(gray, dtype=np.float32)
        dct = _DCT_MATRIX @ pixels @ _DCT_MATRIX.T
        low_freq = dct[:8, :8].flatten()
        # Exclude DC term [0] when calculating median threshold
        median_val = float(np.median(low_freq[1:]))
        bits = 0
        for val in low_freq:
            bits = (bits << 1) | (1 if val > median_val else 0)
        return f"{bits:016x}"
    except Exception:
        return None


def url_cache_key(url: str) -> str:
    return hashlib.sha256(url.encode("utf-8")).hexdigest()
