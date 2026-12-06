"""Pictures drawn on this machine by Luna Sentia's image model (Qwen-Image, in Sentia's imagegen), for any Luna app.

Identical in every Luna app: the original is Luna_Sentia/common/local_images.py, and common/sync.sh copies it.

A picture takes one to four minutes, with the GPU to itself, so it is drawn in the background: LocalDrawings.start
returns at once, and the app's ``keep`` stores the picture (in Luna Visia) once it is drawn. get() says how it is
going, only to the person who asked for it. Drawings are kept in memory, for the one backend that started them.
"""

from __future__ import annotations

import contextvars
import threading
import time
import uuid
from collections import OrderedDict
from collections.abc import Callable
from dataclasses import dataclass, field
from typing import Any

import httpx

from app.core import tenancy

# Sentia's image service on luna_sentia_network; "" turns local pictures off.
DEFAULT_URL = "http://luna-sentia-imagegen:8000"
# The pixels of a picture, about RESOLUTION x RESOLUTION in the asked shape: 1024 draws in one to three minutes.
RESOLUTION = 1024
# The shared look of a picture that is not a photo of something real: appended to an app's own description.
NO_TEXT = "No text, no letters, no numbers, no logos, no watermark."


class LocalImageError(ValueError):
    """The local image model could not take or draw the picture; the message says why, for the person."""


class LocalImageModel:
    """Luna Sentia's image service: queue a picture, follow it, fetch it."""

    def __init__(self, url: str = DEFAULT_URL, resolution: int = RESOLUTION, timeout_seconds: float = 1200.0,
                 poll_seconds: float = 3.0, transport: httpx.BaseTransport | None = None) -> None:
        self.url = url.strip().rstrip("/")
        self.resolution = resolution
        self.timeout_seconds = timeout_seconds
        self.poll_seconds = poll_seconds
        self.client = httpx.Client(base_url=self.url or "https://unset.invalid", transport=transport,
                                   timeout=httpx.Timeout(30.0, connect=5.0))

    def availability(self) -> dict[str, Any]:
        """Whether a picture can be drawn now, and if not, why, in words for the person."""
        if not self.url:
            return {"available": False, "reason": "Luna Sentia's image model is turned off for this app."}
        try:
            reply = self.client.get("/health")
            health = reply.json() if reply.status_code == 200 else {}
        except (httpx.HTTPError, ValueError):
            return {"available": False, "reason": "Luna Sentia's image model cannot be reached; is Luna Sentia running?"}
        if health.get("ready"):
            return {"available": True, "reason": ""}
        if health.get("preparing"):
            return {"available": False, "reason": "Luna Sentia's image model is still being downloaded (first start)."}
        return {"available": False, "reason": "Luna Sentia's image model is not ready; see its container's log."}

    def draw(self, prompt: str, aspect: float = 1.0, progress: Callable[[str], None] | None = None) -> bytes:
        """The PNG of ``prompt`` in the shape ``aspect`` (width / height), once drawn; progress hears each stage."""
        try:
            reply = self.client.post("/pictures", json={"prompt": prompt, "resolution": self.resolution,
                                                        "aspect": aspect})
        except httpx.HTTPError as error:
            raise LocalImageError("Luna Sentia's image model cannot be reached; is Luna Sentia running?") from error
        if reply.status_code != 202:
            raise LocalImageError(f"Luna Sentia's image model refused the picture: {error_of(reply)}")
        picture = reply.json()["id"]
        deadline = time.monotonic() + self.timeout_seconds
        while True:
            state = self.state(picture)
            if progress:
                progress(state.get("status", ""))
            if state.get("status") == "done":
                image = self.client.get(f"/pictures/{picture}/image")
                image.raise_for_status()
                return image.content
            if state.get("status") in ("failed", "cancelled"):
                raise LocalImageError(f"The picture was not drawn: {state.get('error') or state['status']}.")
            if time.monotonic() > deadline:
                self.cancel(picture)
                raise LocalImageError(f"The picture took more than {round(self.timeout_seconds / 60)} minutes.")
            time.sleep(self.poll_seconds)

    def state(self, picture: str) -> dict[str, Any]:
        try:
            reply = self.client.get(f"/pictures/{picture}")
        except httpx.HTTPError as error:
            raise LocalImageError("Luna Sentia's image model stopped answering while drawing.") from error
        if reply.status_code == 404:
            raise LocalImageError("Luna Sentia's image model restarted and lost the picture; please try again.")
        reply.raise_for_status()
        return reply.json()

    def cancel(self, picture: str) -> None:
        try:
            self.client.delete(f"/pictures/{picture}")
        except httpx.HTTPError:
            pass


def error_of(reply: httpx.Response) -> str:
    try:
        return str(reply.json().get("error") or reply.status_code)
    except ValueError:
        return str(reply.status_code)


@dataclass
class Drawing:
    id: str
    user: str
    subject: str
    # queued, reading (the prompt), drawing, storing (in the app, e.g. in Luna Visia), done or failed.
    status: str = "queued"
    error: str = ""
    result: dict[str, Any] | None = None
    started: float = field(default_factory=time.time)
    finished: float = 0.0

    def public(self) -> dict[str, Any]:
        seconds = (self.finished or time.time()) - self.started
        return {"id": self.id, "subject": self.subject, "status": self.status, "error": self.error,
                "result": self.result, "seconds": round(seconds)}

    @property
    def running(self) -> bool:
        return self.status not in ("done", "failed")


class LocalDrawings:
    """Pictures being drawn in the background, each stored by the app once drawn."""

    KEPT = 200

    def __init__(self, model: LocalImageModel) -> None:
        self.model = model
        self.drawings: OrderedDict[str, Drawing] = OrderedDict()
        self.lock = threading.Lock()

    def availability(self) -> dict[str, Any]:
        return self.model.availability()

    def start(self, subject: str, prompt: str, keep: Callable[[bytes], dict[str, Any]],
              aspect: float = 1.0) -> dict[str, Any]:
        """Draw ``prompt`` in the background and hand the picture to ``keep``, as the person asking. A subject the
        person is already having drawn is not drawn twice: that drawing is returned instead."""
        user = tenancy.current()
        with self.lock:
            for drawing in self.drawings.values():
                if drawing.user == user and drawing.subject == subject and drawing.running:
                    return drawing.public()
        available = self.model.availability()
        if not available["available"]:
            raise LocalImageError(available["reason"])
        drawing = Drawing(uuid.uuid4().hex, user, subject)
        with self.lock:
            self.drawings[drawing.id] = drawing
            while len(self.drawings) > self.KEPT:
                self.drawings.popitem(last=False)
        # The thread carries on as this person (tenancy), as every Luna app's background work must.
        context = contextvars.copy_context()
        threading.Thread(target=context.run, args=(self.run, drawing, prompt, aspect, keep), daemon=True,
                         name=f"drawing-{drawing.id[:8]}").start()
        return drawing.public()

    def run(self, drawing: Drawing, prompt: str, aspect: float, keep: Callable[[bytes], dict[str, Any]]) -> None:
        try:
            picture = self.model.draw(prompt, aspect, progress=lambda status: setattr(drawing, "status", status))
            drawing.status = "storing"
            drawing.result = keep(picture)
            drawing.status = "done"
        except Exception as error:
            drawing.status, drawing.error = "failed", str(error) or type(error).__name__
        finally:
            drawing.finished = time.time()

    def get(self, drawing_id: str) -> dict[str, Any] | None:
        """A drawing of the person asking, or None."""
        drawing = self.drawings.get(drawing_id)
        if drawing is None or drawing.user != tenancy.current():
            return None
        return drawing.public()
