from __future__ import annotations

import asyncio
import csv
import io
import threading
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

import httpx
import numpy as np
from PIL import Image

from app.core.config import Settings
from app.core.schemas import ContentRating
from app.services.content_filter import contains_hard_blacklisted_tags

try:
    import onnxruntime as ort  # type: ignore

    HAS_ONNXRUNTIME = True
except Exception:
    ort = None
    HAS_ONNXRUNTIME = False


MODEL_REPO = "SmilingWolf/wd-vit-tagger-v3"
MODEL_FILENAME = "model.onnx"
TAGS_FILENAME = "selected_tags.csv"

HF_ENDPOINTS = (
    "https://huggingface.co",
    "https://hf-mirror.com",
)


@dataclass
class WD14TagResult:
    tags: List[str]
    characters: List[str]
    rating: ContentRating
    rating_scores: Dict[str, float]
    hard_blacklisted: bool
    provider: str


class WD14TaggerService:
    """
    Local WD14 / WD-ViT-Tagger-v3 ONNX Runtime auto-tagger & rating assistant.
    - Lazy-loads model.onnx + selected_tags.csv from `settings.wd14_model_dir`.
    - Prefers GPU (CUDA / DirectML) when available, gracefully falling back to CPU.
    - Includes built-in async model downloader with mirror fallback.
    """

    def __init__(self, settings: Settings) -> None:
        self.settings = settings
        self.model_dir = Path(settings.wd14_model_dir)
        self.model_path = self.model_dir / MODEL_FILENAME
        self.tags_path = self.model_dir / TAGS_FILENAME

        self._lock = threading.Lock()
        self._session: Any = None
        self._input_name: str = ""
        self._input_size: int = 448
        self._active_provider: str = "none"
        self._tag_names: List[str] = []
        self._rating_indexes: List[int] = []
        self._general_indexes: List[int] = []
        self._character_indexes: List[int] = []

        self._download_task: Optional[asyncio.Task] = None
        self._download_state: str = "idle"  # idle | downloading | ready | error
        self._download_progress: float = 0.0
        self._download_message: str = ""

    @property
    def is_model_present(self) -> bool:
        return (
            self.model_path.exists()
            and self.model_path.stat().st_size > 1_000_000
            and self.tags_path.exists()
            and self.tags_path.stat().st_size > 1_000
        )

    @property
    def is_ready(self) -> bool:
        return HAS_ONNXRUNTIME and self.is_model_present

    def status_dict(self) -> Dict[str, Any]:
        available_providers: List[str] = []
        if HAS_ONNXRUNTIME and ort is not None:
            try:
                available_providers = list(ort.get_available_providers())
            except Exception:
                available_providers = []
        state = self._download_state
        if state == "idle" and self.is_model_present:
            state = "ready"
        return {
            "runtimeAvailable": HAS_ONNXRUNTIME,
            "modelPresent": self.is_model_present,
            "ready": self.is_ready,
            "modelRepo": MODEL_REPO,
            "modelDir": str(self.model_dir),
            "modelSizeMb": round(self.model_path.stat().st_size / (1024 * 1024), 1)
            if self.model_path.exists()
            else 0.0,
            "activeProvider": self._active_provider,
            "availableProviders": available_providers,
            "downloadState": state,
            "downloadProgress": round(self._download_progress, 3),
            "downloadMessage": self._download_message,
        }

    def _load_tags_csv(self) -> None:
        names: List[str] = []
        ratings: List[int] = []
        generals: List[int] = []
        characters: List[int] = []
        with self.tags_path.open("r", encoding="utf-8", newline="") as fh:
            reader = csv.DictReader(fh)
            for idx, row in enumerate(reader):
                name = (row.get("name") or "").strip().lower()
                cat = int(row.get("category") or 0)
                names.append(name)
                if cat == 9:
                    ratings.append(idx)
                elif cat == 0:
                    generals.append(idx)
                elif cat == 4:
                    characters.append(idx)
        self._tag_names = names
        self._rating_indexes = ratings
        self._general_indexes = generals
        self._character_indexes = characters

    def _ensure_loaded(self) -> None:
        if not HAS_ONNXRUNTIME or ort is None:
            raise RuntimeError("onnxruntime is not installed in the gateway Python environment.")
        if not self.is_model_present:
            raise RuntimeError("WD14 model files are not downloaded yet.")
        with self._lock:
            if self._session is not None:
                return
            self._load_tags_csv()
            avail = set(ort.get_available_providers())
            preferred: List[str] = []
            if self.settings.wd14_use_gpu:
                for gpu_ep in ("CUDAExecutionProvider", "DmlExecutionProvider"):
                    if gpu_ep in avail:
                        preferred.append(gpu_ep)
            if "CPUExecutionProvider" in avail:
                preferred.append("CPUExecutionProvider")
            if not preferred:
                preferred = list(avail)

            sess = ort.InferenceSession(str(self.model_path), providers=preferred)
            inp = sess.get_inputs()[0]
            self._session = sess
            self._input_name = inp.name
            shape = inp.shape
            if len(shape) >= 3 and isinstance(shape[1], int) and shape[1] > 0:
                self._input_size = int(shape[1])
            else:
                self._input_size = 448
            active = sess.get_providers()
            self._active_provider = active[0] if active else "CPUExecutionProvider"

    def _preprocess_image(self, image_bytes: bytes) -> np.ndarray:
        size = self._input_size
        with Image.open(io.BytesIO(image_bytes)) as img:
            if getattr(img, "is_animated", False):
                img.seek(0)
            rgba = img.convert("RGBA")
            canvas = Image.new("RGBA", rgba.size, (255, 255, 255, 255))
            canvas.alpha_composite(rgba)
            rgb = canvas.convert("RGB")
            w, h = rgb.size
            max_dim = max(w, h)
            padded = Image.new("RGB", (max_dim, max_dim), (255, 255, 255))
            padded.paste(rgb, ((max_dim - w) // 2, (max_dim - h) // 2))
            if max_dim != size:
                padded = padded.resize((size, size), Image.Resampling.BICUBIC)
            arr = np.asarray(padded, dtype=np.float32)
        # SmilingWolf WD v3 expects BGR float32 [0..255] with shape (1, H, W, 3)
        bgr = arr[:, :, ::-1]
        return np.expand_dims(bgr, axis=0)

    def _infer_sync(
        self,
        image_bytes: bytes,
        general_threshold: float = 0.35,
        character_threshold: float = 0.85,
        max_tags: int = 35,
    ) -> WD14TagResult:
        self._ensure_loaded()
        tensor = self._preprocess_image(image_bytes)
        with self._lock:
            probs = self._session.run(None, {self._input_name: tensor})[0][0]

        rating_scores: Dict[str, float] = {}
        for idx in self._rating_indexes:
            if idx < len(probs):
                rating_scores[self._tag_names[idx]] = float(probs[idx])

        best_rating_key = max(rating_scores, key=rating_scores.get) if rating_scores else "questionable"
        rating_map = {
            "general": ContentRating.general,
            "sensitive": ContentRating.sensitive,
            "questionable": ContentRating.questionable,
            "explicit": ContentRating.explicit,
        }
        inferred_rating = rating_map.get(best_rating_key, ContentRating.questionable)

        char_pairs: List[Tuple[str, float]] = []
        for idx in self._character_indexes:
            score = float(probs[idx])
            if score >= character_threshold:
                char_pairs.append((self._tag_names[idx], score))
        char_pairs.sort(key=lambda x: x[1], reverse=True)
        characters = [c for c, _ in char_pairs[:8]]

        gen_pairs: List[Tuple[str, float]] = []
        for idx in self._general_indexes:
            score = float(probs[idx])
            if score >= general_threshold:
                gen_pairs.append((self._tag_names[idx], score))
        gen_pairs.sort(key=lambda x: x[1], reverse=True)
        tags = characters + [t for t, _ in gen_pairs[:max_tags]]

        hard_blocked = contains_hard_blacklisted_tags(tags)
        return WD14TagResult(
            tags=tags,
            characters=characters,
            rating=inferred_rating,
            rating_scores={k: round(v, 4) for k, v in rating_scores.items()},
            hard_blacklisted=hard_blocked,
            provider=self._active_provider,
        )

    async def tag_image(
        self,
        image_bytes: bytes,
        *,
        general_threshold: float = 0.35,
        character_threshold: float = 0.85,
        max_tags: int = 35,
    ) -> WD14TagResult:
        return await asyncio.to_thread(
            self._infer_sync,
            image_bytes,
            general_threshold,
            character_threshold,
            max_tags,
        )

    def start_download_background(self) -> Dict[str, Any]:
        if self.is_model_present:
            self._download_state = "ready"
            self._download_progress = 1.0
            self._download_message = "Model already downloaded."
            return self.status_dict()
        if self._download_task is not None and not self._download_task.done():
            return self.status_dict()
        self._download_state = "downloading"
        self._download_progress = 0.01
        self._download_message = "Starting WD-ViT-Tagger-v3 download..."
        self._download_task = asyncio.create_task(self._download_worker())
        return self.status_dict()

    async def _download_file(self, client: httpx.AsyncClient, rel_path: str, dest: Path, weight_start: float, weight_span: float) -> None:
        last_err: Optional[Exception] = None
        tmp_path = dest.with_suffix(dest.suffix + ".part")
        for base in HF_ENDPOINTS:
            url = f"{base}/{MODEL_REPO}/resolve/main/{rel_path}"
            try:
                self._download_message = f"Downloading {rel_path} from {base}..."
                async with client.stream("GET", url) as resp:
                    resp.raise_for_status()
                    total = int(resp.headers.get("content-length") or 0)
                    done = 0
                    with tmp_path.open("wb") as out:
                        async for chunk in resp.aiter_bytes(chunk_size=131072):
                            out.write(chunk)
                            done += len(chunk)
                            if total > 0:
                                self._download_progress = min(
                                    0.99, weight_start + weight_span * (done / total)
                                )
                tmp_path.replace(dest)
                return
            except Exception as exc:
                last_err = exc
                if tmp_path.exists():
                    try:
                        tmp_path.unlink()
                    except Exception:
                        pass
        raise RuntimeError(f"Failed to download {rel_path}: {last_err}")

    async def _download_worker(self) -> None:
        try:
            self.model_dir.mkdir(parents=True, exist_ok=True)
            async with httpx.AsyncClient(
                proxy=self.settings.effective_proxy,
                follow_redirects=True,
                timeout=httpx.Timeout(60.0, connect=15.0, read=60.0),
                headers={"User-Agent": "AnimeAggregator/3.0"},
            ) as client:
                await self._download_file(client, TAGS_FILENAME, self.tags_path, 0.02, 0.05)
                await self._download_file(client, MODEL_FILENAME, self.model_path, 0.07, 0.92)
            self._download_state = "ready"
            self._download_progress = 1.0
            self._download_message = "WD-ViT-Tagger-v3 ready."
        except Exception as exc:
            self._download_state = "error"
            self._download_message = str(exc)
