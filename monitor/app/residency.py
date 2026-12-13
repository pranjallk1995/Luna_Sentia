"""Which models live on the GPU: the resident models stay, every other model visits.

The GPU (12 GB) holds Luna Socia's models (her chat model and the vision model that reads
the owner's photos) or the apps' working models, not both. The resident models
(``SENTIA_RESIDENT_MODEL``, comma-separated, each at its ``SENTIA_RESIDENT_CONTEXT``) are
asked to stay loaded for good; any other model gets a short stay (``SENTIA_GUEST_KEEP_ALIVE``), whatever the app asked, so a Visia batch's vision
model leaves soon after the batch ends. Once nothing has used a model for a while, the
GPU has room again, and Sentia's image service is not making a picture, the missing resident models are
loaded back, so Luna answers at once instead of after a reload.

Requests that ask for a model to leave (``keep_alive`` 0) are passed on unchanged.
The image service unloads every model before a picture itself, straight from Ollama. A load
and a picture never overlap: the image service waits while ``loading`` is set (it reads it from
the monitor's /health), and a picture queued during a load stops it before the next model.
"""

from __future__ import annotations

import asyncio
import json
import logging
import time
from typing import Any

import httpx

from app.calls import MODEL_ENDPOINTS
from app.live import LiveState

logger = logging.getLogger(__name__)
CHECK_SECONDS = 5.0
# Room left free beside the resident model, for the desktop and the CUDA contexts of
# processes that come and go.
MARGIN_MB = 300.0


def leaving_now(value: Any) -> bool:
    return value in (0, "0", "0s", "0m")


def residents(models: str, contexts: int | str) -> list[tuple[str, int]]:
    """Each resident model with its context: one context for all, or one per model in the same order."""
    names = [name.strip() for name in models.split(",") if name.strip()]
    sizes = [int(size) for size in str(contexts).split(",") if size.strip()] or [8192]
    return [(name, sizes[min(i, len(sizes) - 1)]) for i, name in enumerate(names)]


class Residency:
    def __init__(self, live: LiveState, upstream_url: str, resident: str, resident_context: int | str,
                 guest_keep_alive: str, idle_seconds: float, imagegen_url: str = "",
                 transport: httpx.AsyncBaseTransport | None = None, clock=time.monotonic) -> None:
        self.live = live
        self.resident = resident
        self.residents = residents(resident, resident_context)
        self.guest_keep_alive = guest_keep_alive
        self.idle_seconds = idle_seconds
        self.imagegen_url = imagegen_url.rstrip("/")
        self.client = httpx.AsyncClient(base_url=upstream_url, transport=transport, timeout=httpx.Timeout(600.0, connect=10.0))
        self.clock = clock
        self.last_activity = clock()
        # Each resident model's VRAM when last loaded, to know whether it fits again.
        self.resident_mb: dict[str, float] = {}
        self.state = "idle"
        # Set from before the last check of the image service until the load ends, so a picture
        # queued meanwhile waits instead of drawing beside a model being loaded.
        self.loading = False

    @staticmethod
    def same_model(a: str | None, b: str | None) -> bool:
        def full(name: str | None) -> str:
            name = (name or "").strip()
            return name if ":" in name else f"{name}:latest"
        return full(a) == full(b)

    def rewrite(self, path: str, body: bytes) -> bytes:
        """The request with the stay its model gets; anything unreadable passes unchanged."""
        self.last_activity = self.clock()
        if not self.residents or path not in MODEL_ENDPOINTS:
            return body
        try:
            request = json.loads(body)
        except ValueError:
            return body
        if not isinstance(request, dict) or not request.get("model"):
            return body
        asked = request.get("keep_alive")
        if leaving_now(asked):
            return body
        context = next((size for name, size in self.residents if self.same_model(request["model"], name)), None)
        request["keep_alive"] = -1 if context else self.guest_keep_alive
        # A resident model asked without a context (embedding calls) gets its own, so Ollama never
        # reloads it at its default context.
        if context and path.startswith("/api/") and not (request.get("options") or {}).get("num_ctx"):
            request["options"] = {**(request.get("options") or {}), "num_ctx": context}
        return json.dumps(request).encode()

    def touched(self) -> None:
        self.last_activity = self.clock()

    # Bringing the resident models back

    def missing(self) -> list[tuple[str, int]]:
        """The resident models not loaded now, noting the VRAM of those that are."""
        absent = []
        for name, context in self.residents:
            model = next((m for m in self.live.models if self.same_model(m.get("name"), name)), None)
            if model is None:
                absent.append((name, context))
            elif model.get("vram_mb"):
                self.resident_mb[name] = model["vram_mb"]
        return absent

    def resident_loaded(self) -> bool:
        return not self.missing()

    def free_vram_mb(self) -> float | None:
        sample = self.live.samples[-1] if self.live.samples else None
        if not sample or sample.get("vram_total_mb") is None or sample.get("vram_used_mb") is None:
            return None
        return sample["vram_total_mb"] - sample["vram_used_mb"]

    async def imagegen_busy(self) -> bool:
        """Whether the image service is making a picture (or preparing its weights): it has the GPU then."""
        if not self.imagegen_url:
            return False
        try:
            async with httpx.AsyncClient(timeout=3.0) as client:
                return bool((await client.get(f"{self.imagegen_url}/status")).json().get("busy"))
        except (httpx.HTTPError, ValueError):
            return False

    async def why_not_now(self) -> str | None:
        """None when the missing resident models should be loaded now, else the reason to wait."""
        absent = self.missing()
        if not absent:
            return "loaded"
        if self.live.in_flight:
            return "a model is working"
        if self.clock() - self.last_activity < self.idle_seconds:
            return "recently busy"
        # Visiting Ollama models still loaded count as room: Ollama unloads them to make
        # space, which is what should happen once the apps have gone quiet.
        free = self.free_vram_mb()
        visitors = sum(model.get("vram_mb") or 0 for model in self.live.models)
        sizes = [self.resident_mb.get(name) for name, _ in absent]
        if all(sizes) and free is not None and free + visitors < sum(sizes) + MARGIN_MB:
            return "an app's own model still holds the GPU"
        if await self.imagegen_busy():
            return "a picture is being made"
        return None

    async def load(self) -> None:
        """The missing resident models, in the order they are listed (Socia's chat model first)."""
        for name, context in self.missing():
            # A picture queued since the check has the GPU: it unloads what was loaded so far.
            if await self.imagegen_busy():
                return
            body = {"model": name, "keep_alive": -1, "options": {"num_ctx": context}}
            reply = await self.client.post("/api/generate", json=body)
            # An embedding model "does not support generate": an empty embed loads it instead.
            if reply.status_code == 400 and "support generate" in reply.text:
                reply = await self.client.post("/api/embed", json={**body, "input": []})
            reply.raise_for_status()

    async def run(self) -> None:
        while True:
            await asyncio.sleep(CHECK_SECONDS)
            self.loading = True
            try:
                reason = await self.why_not_now()
                if reason is None:
                    self.state = "loading"
                    logger.info("Loading the resident models back: %s", ", ".join(n for n, _ in self.missing()))
                    await self.load()
                    self.touched()
                    reason = "loaded" if self.resident_loaded() else "a picture is being made"
                self.state = reason
            except Exception as error:  # noqa: BLE001 - try again on the next check
                self.state = f"could not load: {type(error).__name__}"
                logger.warning("Could not load the resident models: %s", error)
            finally:
                self.loading = False
