"""The owner's page for adding people to Luna and disabling them."""

from __future__ import annotations

import asyncio
import html
import logging
import re
import secrets

import httpx
from itsdangerous import BadSignature, URLSafeTimedSerializer
from starlette.requests import Request
from starlette.responses import RedirectResponse, Response
from starlette.routing import Route

from app.config import AuthConfig
from app.oauth import OAuthStore
from app.pages import form_fields, page
from app.store import OWNER_ID, SessionStore, token_hash

ADMIN_PATH = "/admin"
NOT_ALLOWED = "Not allowed"

logger = logging.getLogger(__name__)
EMAIL = re.compile(r"[^@\s]+@[^@\s.]+(?:\.[^@\s.]+)+")


async def remove_from_apps(
    config: AuthConfig, user_id: str, apps: list[str], transport: httpx.AsyncBaseTransport | None
) -> list[str]:
    """Ask each app to delete this person's data; returns the apps that confirmed."""

    async def remove(client: httpx.AsyncClient, app: str) -> str | None:
        token = config.app_tokens.get(app)
        if not token:
            logger.warning("No API token for %s, so a person's data there stays until retried.", app)
            return None
        try:
            answer = await client.delete(
                f"http://luna-{app}-mcp:8000/api/users/{user_id}",
                headers={"Authorization": f"Bearer {token}", "X-Luna-User": OWNER_ID},
            )
            answer.raise_for_status()
        except httpx.HTTPError as problem:
            logger.warning("%s did not delete a person's data: %s", app, problem)
            return None
        return app

    async with httpx.AsyncClient(timeout=AuthConfig.REMOVE_TIMEOUT_SECONDS, transport=transport) as client:
        done = await asyncio.gather(*(remove(client, app) for app in apps))
    return [app for app in done if app]


EXPIRED = "This page expired. <a style='color:#a5b4fc' href='/admin'>Reload it</a>."
TABLE_STYLE = "<style>td,th{padding:.4rem .8rem .4rem 0;text-align:left;border-bottom:1px solid #333}</style>"


def form(signed: str, action: str, label: str, **fields: str) -> str:
    hidden = "".join(
        f"<input type='hidden' name='{name}' value='{html.escape(value, quote=True)}'>"
        for name, value in {"form": signed, **fields}.items()
    )
    return f"<form method='post' action='/admin/{action}' style='display:inline'>{hidden}<button>{label}</button></form> "


def user_actions(user: dict, signed: str) -> str:
    """The buttons beside a person: none for the owner, retry while a delete is unfinished."""
    if user["id"] == OWNER_ID:
        return "Owner"
    if user["removing"] is not None:
        return form(signed, "delete", "Retry delete", user_id=user["id"], confirmed="yes")
    switch = "disable" if user["active"] else "enable"
    return form(signed, switch, switch.capitalize(), user_id=user["id"]) + form(
        signed, "delete", "Delete", user_id=user["id"]
    )


def user_row(user: dict, signed: str) -> str:
    seen = user["last_seen_at"].strftime("%Y-%m-%d %H:%M UTC") if user["last_seen_at"] else "Never"
    state = "Active" if user["active"] else "Disabled"
    if user["removing"] is not None:
        state = f"Deleting; waiting on {html.escape(', '.join(user['removing']))}"
    return f"<tr><td>{html.escape(user['email'])}</td><td>{state}</td><td>{seen}</td><td>{user_actions(user, signed)}</td></tr>"


def app_row(app: str, hidden: bool, signed: str) -> str:
    status = "Hidden from others" if hidden else "Shown to everyone"
    label = "Show to everyone" if hidden else "Hide from others"
    switch = form(signed, "apps", label, app=app, hidden="no" if hidden else "yes")
    return f"<tr><td>Luna {app.capitalize()}</td><td>{status}</td><td>{switch}</td></tr>"


class AdminPages:
    """The owner's user list and the forms that change it."""

    def __init__(
        self, config: AuthConfig, sessions: SessionStore, oauth: OAuthStore, transport: httpx.AsyncBaseTransport | None
    ) -> None:
        self.config = config
        self.sessions = sessions
        self.oauth = oauth
        self.transport = transport
        self.signer = URLSafeTimedSerializer(config.secret, salt="luna-admin-form")

    def owner_session(self, request: Request) -> str | None:
        """The session token, if it belongs to the owner."""
        token = request.cookies.get(self.config.cookie_name, "")
        user = self.sessions.get(token) if token else None
        return token if user and user["user_id"] == OWNER_ID else None

    async def overview(self, request: Request) -> Response:
        token = self.owner_session(request)
        if token is None:
            if not request.cookies.get(self.config.cookie_name):
                return RedirectResponse(f"/login?next={self.config.public_url}/admin", 303)
            return page(NOT_ALLOWED, "Only the owner manages Luna's users.", 403)
        signed = self.signer.dumps({"session": token_hash(token)})
        rows = "".join(user_row(user, signed) for user in self.sessions.users())
        add = (
            "<form method='post' action='/admin/add' style='margin-top:1.5rem'>"
            f"<input type='hidden' name='form' value='{html.escape(signed, quote=True)}'>"
            "<label>Google account <input name='email' type='email' required></label> <button>Add user</button></form>"
        )
        table = "<table><tr><th>Account</th><th>Status</th><th>Last seen</th><th></th></tr>" + rows + "</table>"
        hidden = set(self.sessions.hidden_apps())
        app_rows = "".join(app_row(app, app in hidden, signed) for app in AuthConfig.APPS)
        apps = (
            "<h2>Apps</h2><p>A hidden app disappears from the home page for everyone but you, and its "
            "UI and connector refuse them within a minute. Their data stays.</p>"
            f"<table><tr><th>App</th><th>Status</th><th>Change to</th></tr>{app_rows}</table>"
        )
        return page("Luna users", TABLE_STYLE + table + add + apps)

    def valid_form(self, request: Request, fields: dict[str, str]) -> bool:
        token = self.owner_session(request)
        try:
            signed = self.signer.loads(fields.get("form", ""), max_age=AuthConfig.ADMIN_FORM_SECONDS)
        except BadSignature:
            return False
        return token is not None and secrets.compare_digest(signed["session"], token_hash(token))

    def change(self, apply):
        async def endpoint(request: Request) -> Response:
            fields = await form_fields(request)
            if not self.valid_form(request, fields):
                return page(NOT_ALLOWED, EXPIRED, 403)
            try:
                apply(fields)
            except ValueError as problem:
                return page("Not changed", html.escape(str(problem)), 400)
            return RedirectResponse(ADMIN_PATH, 303)

        return endpoint

    async def delete(self, request: Request) -> Response:
        """Ask once to confirm, then shut the person out and remove their data from every app."""
        fields = await form_fields(request)
        if not self.valid_form(request, fields):
            return page(NOT_ALLOWED, EXPIRED, 403)
        user_id = fields.get("user_id", "")
        target = self.sessions.user(user_id)
        if target is None or user_id == OWNER_ID:
            return page("Not changed", "That person cannot be deleted.", 400)
        if fields.get("confirmed") != "yes":
            email = html.escape(target["email"])
            return page(
                "Delete this person?",
                f"<p>This permanently deletes <b>{email}</b> and everything they have in every Luna app: "
                "their data, files, and public links. It cannot be undone.</p>"
                + form(fields["form"], "delete", "Delete for good", user_id=user_id, confirmed="yes")
                + "<a style='color:#a5b4fc' href='/admin'>Cancel</a>",
            )
        pending = self.sessions.start_removal(user_id, AuthConfig.APPS)
        self.oauth.revoke_user(user_id)
        removed = await remove_from_apps(self.config, user_id, pending, self.transport)
        remaining = self.sessions.finish_removal(user_id, removed)
        if remaining:
            return page(
                "Not fully deleted yet",
                f"{html.escape(target['email'])} can no longer sign in, but these apps did not confirm: "
                f"<b>{html.escape(', '.join(remaining))}</b>. Their data is still there. Start those apps, then "
                "<a style='color:#a5b4fc' href='/admin'>retry from the user list</a>.",
                # Not a 5xx: Cloudflare would show its own error page instead of this one.
                409,
            )
        return RedirectResponse(ADMIN_PATH, 303)

    def show_or_hide(self, fields: dict[str, str]) -> None:
        if fields.get("app") not in AuthConfig.APPS:
            raise ValueError("That is not a Luna app.")
        self.sessions.set_app_hidden(fields["app"], fields.get("hidden") == "yes")

    def add(self, fields: dict[str, str]) -> None:
        email = fields.get("email", "").strip().casefold()
        if not EMAIL.fullmatch(email):
            raise ValueError("That does not look like an email address.")
        self.sessions.add_user(email)

    def disable(self, fields: dict[str, str]) -> None:
        self.sessions.set_active(fields.get("user_id", ""), False)
        self.oauth.revoke_user(fields.get("user_id", ""))

    def enable(self, fields: dict[str, str]) -> None:
        self.sessions.set_active(fields.get("user_id", ""), True)

    def routes(self) -> list[Route]:
        return [
            Route(ADMIN_PATH, self.overview),
            Route("/admin/add", self.change(self.add), methods=["POST"]),
            Route("/admin/disable", self.change(self.disable), methods=["POST"]),
            Route("/admin/enable", self.change(self.enable), methods=["POST"]),
            Route("/admin/delete", self.delete, methods=["POST"]),
            Route("/admin/apps", self.change(self.show_or_hide), methods=["POST"]),
        ]


def admin_routes(
    config: AuthConfig, sessions: SessionStore, oauth: OAuthStore, transport: httpx.AsyncBaseTransport | None = None
) -> list[Route]:
    return AdminPages(config, sessions, oauth, transport).routes()
