"""The monitor's page and its data, for the owner only, behind Luna's single sign-on."""

from __future__ import annotations

import hashlib

import asyncio
import html
import json
import time
from pathlib import Path
from typing import Any
from urllib.parse import quote

import httpx
from starlette.applications import Starlette
from starlette.requests import Request
from starlette.responses import FileResponse, HTMLResponse, JSONResponse, RedirectResponse, Response, StreamingResponse
from starlette.routing import Mount, Route
from starlette.staticfiles import StaticFiles

from app.config import MonitorConfig
from app.insights import signals
from app.live import LiveState
from app.storage import Storage
from app.store import MAX_HISTORY_SECONDS, MonitorStore

STATIC = Path(__file__).parent / "static"


def asset_version() -> str:
    """A short hash of the page's own files, so a new release gets new asset URLs.

    Browsers and Cloudflare's cache keep .css and .js files; a changed URL makes
    them fetch the new ones at once instead of showing the old layout.
    """
    digest = hashlib.sha256()
    for name in ("app.js", "styles.css"):
        digest.update((STATIC / name).read_bytes())
    return digest.hexdigest()[:12]


class Assets(StaticFiles):
    """Static files that browsers check again before reusing."""

    async def get_response(self, path: str, scope) -> Response:
        response = await super().get_response(path, scope)
        response.headers["Cache-Control"] = "no-cache"
        return response
LIVE_TICK_SECONDS = 1.0


def message_page(title: str, message: str, status: int) -> HTMLResponse:
    return HTMLResponse(
        "<!doctype html><meta charset='utf-8'><meta name='viewport' content='width=device-width,initial-scale=1'>"
        f"<title>{html.escape(title)}</title>"
        "<body style='font-family:ui-monospace,monospace;background:#111;color:#f5f5f5;display:grid;place-items:center;"
        f"min-height:90vh;margin:0 16px'><main style='max-width:40rem'><h1>{html.escape(title)}</h1><p>{message}</p></main>",
        status_code=status,
    )


class Sessions:
    """Who a luna_sso cookie belongs to, asked of Sentia's auth service and remembered briefly."""

    def __init__(self, config: MonitorConfig, transport: httpx.AsyncBaseTransport | None = None) -> None:
        self.url = f"{config.auth_internal_url}/session"
        self.client = httpx.AsyncClient(transport=transport, timeout=5.0)
        self.known: dict[str, tuple[dict[str, Any] | None, float]] = {}

    async def user(self, token: str | None) -> dict[str, Any] | None:
        if not token:
            return None
        cached = self.known.get(token)
        if cached and time.monotonic() - cached[1] < MonitorConfig.SESSION_RECHECK_SECONDS:
            return cached[0]
        try:
            response = await self.client.get(self.url, headers={MonitorConfig.SESSION_HEADER: token})
            user = response.json() if response.status_code == 200 else None
        except (httpx.HTTPError, ValueError):
            # Auth briefly unreachable: keep a session confirmed earlier, never invent one.
            return cached[0] if cached else None
        if len(self.known) > 256:
            self.known.clear()
        self.known[token] = (user, time.monotonic())
        return user


def chosen(request: Request) -> tuple[list[str], list[str]]:
    """The apps and models the page filters by (?apps=a,b&models=x,y); empty lists mean all."""
    def names(key: str) -> list[str]:
        return [name.strip() for name in request.query_params.get(key, "").split(",") if name.strip()][:50]
    return names("apps"), names("models")


def matches(call: dict[str, Any], apps: list[str], models: list[str]) -> bool:
    return (not apps or call.get("app") in apps) and (not models or call.get("model") in models)


def live_signals(live: LiveState, apps: list[str] | None = None, models: list[str] | None = None) -> dict[str, Any]:
    snapshot = live.snapshot()
    calls = [c for c in snapshot["calls"] if matches(c, apps or [], models or [])]
    in_flight = [c for c in snapshot["in_flight"] if matches(c, apps or [], models or [])]
    intervals = [{"started_at": c["started_at"], "finished_at": c["finished_at"]} for c in calls]
    intervals += [{"started_at": c["started_at"], "finished_at": snapshot["now"]} for c in in_flight]
    return signals(calls, intervals, snapshot["samples"], [])


class MonitorPages:
    """The model monitor's page, its live stream and history, for the owner only."""

    residency = None  # app.residency.Residency, when the monitor runs one

    def __init__(
        self,
        config: MonitorConfig,
        live: LiveState,
        store: MonitorStore | None,
        auth_transport: httpx.AsyncBaseTransport | None = None,
        storage: Storage | None = None,
    ) -> None:
        self.config = config
        self.live = live
        self.store = store
        self.auth_transport = auth_transport
        self.storage = storage
        self.sessions = Sessions(self.config, self.auth_transport)
        self.assets = asset_version()
        self.page = (STATIC / "index.html").read_text().replace("__ASSETS__", self.assets).replace("__BRAND__", MonitorConfig.BRAND)

    async def gate(self, request: Request) -> Response | None:
        """None for the owner; otherwise the page or error to answer with."""
        user = await self.sessions.user(request.cookies.get(MonitorConfig.COOKIE_NAME))
        wants_page = not request.url.path.startswith("/api/")
        if user is None:
            if wants_page:
                here = f"{self.config.public_url}{request.url.path}"
                return RedirectResponse(f"{self.config.auth_public_url}/login?next={quote(here, safe='')}", 303)
            return JSONResponse({"error": "not signed in"}, 401)
        if user.get("user_id") != MonitorConfig.OWNER_ID:
            if wants_page:
                return message_page("Owner only", "The model monitor shows the whole home's hardware, so only the owner can open it.", 403)
            return JSONResponse({"error": "owner only"}, 403)
        return None

    async def index(self, request: Request) -> Response:
        return await self.gate(request) or HTMLResponse(self.page, headers={"Cache-Control": "no-store"})

    async def live_stream(self, request: Request) -> Response:
        if refused := await self.gate(request):
            return refused

        apps, models = chosen(request)

        async def events():
            snapshot = self.live.snapshot()
            snapshot["signals"] = live_signals(self.live, apps, models)
            # A page left open across an upgrade sees a new version and reloads itself.
            snapshot["assets"] = self.assets
            yield f"event: snapshot\ndata: {json.dumps(snapshot)}\n\n"
            last_call, since = snapshot["last_call"], snapshot["samples"][-1]["at"] if snapshot["samples"] else 0.0
            while not await request.is_disconnected():
                await asyncio.sleep(LIVE_TICK_SECONDS)
                update = self.live.snapshot(after_call=last_call, since=since)
                update["signals"] = live_signals(self.live, apps, models)
                last_call = update["last_call"] or last_call
                if update["samples"]:
                    since = update["samples"][-1]["at"]
                yield f"event: update\ndata: {json.dumps(update)}\n\n"

        return StreamingResponse(events(), media_type="text/event-stream",
                                 headers={"Cache-Control": "no-store", "X-Accel-Buffering": "no"})

    async def history(self, request: Request) -> Response:
        if refused := await self.gate(request):
            return refused
        if self.store is None:
            return JSONResponse({"error": "No database is configured."}, 503)
        try:
            end = float(request.query_params.get("end") or time.time())
            span = min(max(float(request.query_params.get("seconds", "3600")), 60.0), MAX_HISTORY_SECONDS)
        except ValueError:
            return JSONResponse({"error": "seconds and end must be numbers."}, 400)
        try:
            data = await asyncio.to_thread(self.store.history, end - span, end, *chosen(request))
        except Exception as error:  # noqa: BLE001 - shown on the page
            return JSONResponse({"error": f"The monitor's database could not be read: {error}"}, 503)
        data["signals"] = signals(data["calls"], data.pop("intervals"), data["samples"], data["events"])
        data["start"], data["end"] = end - span, end
        return JSONResponse(data)

    async def disk(self, request: Request) -> Response:
        """The disk each app takes, for the history page; the same report as the get_storage tool."""
        if refused := await self.gate(request):
            return refused
        if self.storage is None or self.store is None:
            return JSONResponse({"error": "Disk use is not measured here."}, 503)
        databases, problem = None, None
        try:
            databases = await asyncio.to_thread(self.store.database_sizes)
        except Exception as error:  # noqa: BLE001 - shown on the page
            problem = str(error)
        return JSONResponse(self.storage.report(databases, problem))

    async def logout(self, request: Request) -> Response:
        return RedirectResponse(f"{self.config.auth_public_url}/logout?next={quote(self.config.public_url + '/', safe='')}", 303)

    async def health(self, request: Request) -> Response:
        # The image service waits while the resident models are being loaded (see residency.py).
        return JSONResponse({"status": "ok", "loading": bool(self.residency and self.residency.loading)})

    def app(self) -> Starlette:
        return Starlette(routes=[
            Route("/", self.index),
            Route("/api/live", self.live_stream),
            Route("/api/history", self.history),
            Route("/api/storage", self.disk),
            Route("/logout", self.logout),
            Route("/health", self.health),
            Mount("/static", Assets(directory=STATIC), name="static"),
        ])


def create_app(config: MonitorConfig, live: LiveState, store: MonitorStore | None,
               auth_transport: httpx.AsyncBaseTransport | None = None, storage: Storage | None = None,
               residency=None) -> Starlette:
    pages = MonitorPages(config, live, store, auth_transport, storage)
    pages.residency = residency
    return pages.app()
