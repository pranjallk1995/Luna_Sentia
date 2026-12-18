"""Routes of the single sign-on service.

Every Luna app UI sends people to ``/login?next=<app url>``. After one Google
sign-in (or, on a fresh clone without Google configured, the owner's one-click sign-in on
localhost), the ``luna_sso`` cookie is set for the parent domain, so every app
receives it. Apps check it server-side with ``GET /session`` over the private
network; ``/logout`` ends the session for every app at once.
"""

from __future__ import annotations

import html
import secrets
from datetime import timedelta
from typing import Any
from urllib.parse import urlencode

import httpx
from itsdangerous import BadSignature, URLSafeTimedSerializer
from starlette.applications import Starlette
from starlette.requests import Request
from starlette.responses import HTMLResponse, JSONResponse, RedirectResponse, Response
from starlette.routing import Route

from app.admin import admin_routes
from app.config import LOCAL_HOSTS, AuthConfig
from app.google import GoogleSignIn
from app.oauth import OAuthStore, oauth_routes
from app.pages import form_fields, logo, page
from app.pins import pin_routes
from app.store import OWNER_ID, SessionStore

NOT_SIGNED_IN = "Not signed in"
SIGN_IN_TITLE = "Luna sign-in"


class SignOn:
    """The single sign-on service: Google sign-in, the shared session cookie, and the session check apps make."""

    def __init__(
        self,
        config: AuthConfig,
        store: SessionStore,
        google: GoogleSignIn,
        oauth: OAuthStore,
        app_transport: httpx.AsyncBaseTransport | None = None,
    ) -> None:
        self.config = config
        self.store = store
        self.google = google
        self.oauth = oauth
        self.app_transport = app_transport
        self.signer = URLSafeTimedSerializer(self.config.secret, salt="luna-sso-state")
        self.lifetime = timedelta(days=self.config.session_days)

    def session_cookie(self, response: Response, token: str | None) -> None:
        options: dict[str, Any] = {"path": "/", "httponly": True, "secure": self.config.secure_cookies, "samesite": "lax"}
        if self.config.cookie_domain:
            options["domain"] = self.config.cookie_domain
        if token is None:
            response.delete_cookie(self.config.cookie_name, **options)
        else:
            response.set_cookie(self.config.cookie_name, token, max_age=int(self.lifetime.total_seconds()), **options)

    def current(self, request: Request) -> dict[str, Any] | None:
        token = request.cookies.get(self.config.cookie_name)
        return self.store.get(token) if token else None

    def next_url(self, request: Request) -> str | None:
        target = request.query_params.get("next", "")
        return target if target and self.config.allows_next(target) else None

    async def home(self, request: Request) -> Response:
        user = self.current(request)
        if user is None:
            return page(SIGN_IN_TITLE, "You are signed out of every Luna app.")
        admin = "<a class='button' href='/admin'>Manage users</a>" if user["user_id"] == OWNER_ID else ""
        return page(
            SIGN_IN_TITLE,
            f"Signed in to every Luna app as <b>{html.escape(user['email'])}</b>."
            "<div class='actions' style='justify-content:center;margin-top:18px'>"
            f"{admin}<a class='button' href='/pin'>Hidden-items PIN</a>"
            "<a class='button' href='/logout'>Sign out everywhere</a></div>",
        )

    async def login(self, request: Request) -> Response:
        target = self.next_url(request)
        if request.query_params.get("next") and target is None:
            return page("Not a Luna app", "That return address is not a Luna app.", 400)
        # fresh=1 asks Google again even when signed in, to prove it is still this person.
        if self.current(request) is not None and request.query_params.get("fresh") != "1":
            return RedirectResponse(target or "/", 303)
        nonce = secrets.token_urlsafe(16)
        state = self.signer.dumps({"next": target, "nonce": nonce})
        if self.config.google_configured:
            response = RedirectResponse(self.google.authorization_url(state), 303)
        elif self.local(request):
            response = page(
                SIGN_IN_TITLE,
                "Google sign-in is not set up, so on this machine you sign in as the owner."
                "<form method='post' action='/login/owner' style='margin-top:1.2rem'>"
                f"<input type='hidden' name='state' value='{html.escape(state)}'>"
                "<button class='primary'>Continue as owner</button></form>"
                "<p class='muted' style='margin-top:14px'>To sign in with Google instead, or from another "
                "device, set SENTIA_AUTH_GOOGLE_CLIENT_ID, SENTIA_AUTH_GOOGLE_CLIENT_SECRET and "
                "SENTIA_AUTH_OWNER_EMAIL in Luna_Sentia/.env.</p>",
            )
        else:
            return self.not_set_up()
        response.set_cookie(
            AuthConfig.STATE_COOKIE, nonce, max_age=AuthConfig.STATE_MAX_AGE_SECONDS, path="/", httponly=True,
            secure=self.config.secure_cookies, samesite="lax",
        )
        return response

    def local(self, request: Request) -> bool:
        """The owner's one-click sign-in: no Google, and both Sentia and this request on localhost."""
        return self.config.local_sign_in and (request.url.hostname or "").lower() in LOCAL_HOSTS

    def not_set_up(self) -> Response:
        return page("Sign-in is not set up",
                    "Set SENTIA_AUTH_GOOGLE_CLIENT_ID, SENTIA_AUTH_GOOGLE_CLIENT_SECRET and SENTIA_AUTH_OWNER_EMAIL "
                    "in Luna_Sentia/.env. Without them, only this machine's localhost can sign in.", 503)

    def signed_state(self, raw: str, request: Request) -> dict[str, Any] | None:
        """A sign-in's state, if it is fresh and started in this browser."""
        try:
            state = self.signer.loads(raw, max_age=AuthConfig.STATE_MAX_AGE_SECONDS)
        except BadSignature:
            return None
        if not secrets.compare_digest(str(state.get("nonce")), request.cookies.get(AuthConfig.STATE_COOKIE, "")):
            return None
        return state

    def signed_in(self, request: Request, state: dict[str, Any], email: str, name: str | None, picture: str | None) -> Response:
        previous = request.cookies.get(self.config.cookie_name)
        if previous:
            self.store.delete(previous)
        token = self.store.create(email, name, picture, self.lifetime)
        response = RedirectResponse(state.get("next") or "/", 303)
        self.session_cookie(response, token)
        response.delete_cookie(AuthConfig.STATE_COOKIE, path="/")
        return response

    async def owner_login(self, request: Request) -> Response:
        """The one-click sign-in's form posts here."""
        if self.config.google_configured or not self.local(request):
            return self.not_set_up()
        state = self.signed_state((await form_fields(request)).get("state", ""), request)
        if state is None:
            return page(NOT_SIGNED_IN, "This sign-in expired or started in another browser. Start again from the app.", 400)
        return self.signed_in(request, state, self.config.owner_email, "Owner", None)

    async def callback(self, request: Request) -> Response:
        if request.query_params.get("error"):
            return page(NOT_SIGNED_IN, html.escape(request.query_params["error"]), 400)
        if not self.config.google_configured:
            return self.not_set_up()
        try:
            state = self.signer.loads(request.query_params.get("state", ""), max_age=AuthConfig.STATE_MAX_AGE_SECONDS)
        except BadSignature:
            return page(NOT_SIGNED_IN, "This sign-in link expired. Start again from the app.", 400)
        if not secrets.compare_digest(str(state.get("nonce")), request.cookies.get(AuthConfig.STATE_COOKIE, "")):
            return page(NOT_SIGNED_IN, "This sign-in did not start in this browser. Start again from the app.", 400)
        try:
            profile = self.google.user(request.query_params.get("code", ""))
        except Exception:  # noqa: BLE001 - shown to the person signing in
            return page(NOT_SIGNED_IN, "Google did not confirm the sign-in. Start again from the app.", 502)
        email = str(profile.get("email", "")).strip().casefold()
        if not (email and profile.get("email_verified") is True and self.store.active_user(email)):
            return page("Not authorized", f"{html.escape(email or 'This account')} may not use the Luna apps.", 403)
        return self.signed_in(request, state, email, profile.get("name"), profile.get("picture"))

    async def logout(self, request: Request) -> Response:
        token = request.cookies.get(self.config.cookie_name)
        if token:
            self.store.delete(token)
        target = self.next_url(request)
        response = RedirectResponse(target, 303) if target else page("Signed out", "You are signed out of every Luna app.")
        self.session_cookie(response, None)
        return response

    async def session(self, request: Request) -> Response:
        """For app servers: who the session token in ``X-Luna-Session`` belongs to."""
        token = request.headers.get(AuthConfig.SESSION_HEADER, "")
        user = self.store.get(token) if token else None
        if user is None:
            return JSONResponse({"error": "not signed in"}, 401)
        return JSONResponse(
            {"user_id": user["user_id"], "hidden_apps": self.store.hidden_from(user["user_id"]),
             "email": user["email"], "email_verified": True, "name": user["name"],
             "picture": user["picture"],
             "expires_at": user["expires_at"].isoformat()}
        )

    async def owner_gate(self, request: Request) -> Response:
        """For Sentia's proxy (Caddy's forward_auth): lets only the signed-in owner through to an owner-only page.

        Neo4j Browser on a public hostname is one: the graph holds every person's documents. The proxy sends the
        original request's cookies and its address (X-Forwarded-Proto, -Host, -Uri). Signed out, a browser is sent
        to sign in and back; anyone signed in but the owner is refused.

        Letting the owner through, it says who they are, for a page that signs people in from the proxy's headers
        (SonarQube): X-Luna-Login (always "owner"), X-Luna-Email and X-Luna-Name.
        """
        user = self.current(request)
        if user is not None and user["user_id"] == OWNER_ID:
            return Response(status_code=204, headers={
                "X-Luna-Login": "owner",
                "X-Luna-Email": user["email"],
                "X-Luna-Name": (user["name"] or "Owner").encode("ascii", "replace").decode(),
            })
        if user is not None:
            return page("Not authorized", "Only the owner may open this page.", 403)
        headers = request.headers
        original = (f"{headers.get('x-forwarded-proto', 'https')}://{headers.get('x-forwarded-host', '')}"
                    f"{headers.get('x-forwarded-uri', '/')}")
        if not self.config.allows_next(original):
            return page(NOT_SIGNED_IN, "Sign in to Luna as the owner first.", 401)
        return RedirectResponse(f"{self.config.public_url}/login?{urlencode({'next': original})}", 303)

    async def health(self, request: Request) -> Response:
        return JSONResponse({"status": "ok", "version": AuthConfig.VERSION})

    def app(self) -> Starlette:
        return Starlette(
            routes=[
                Route("/", self.home),
                Route("/login", self.login),
                Route("/login/owner", self.owner_login, methods=["POST"]),
                Route("/callback", self.callback),
                Route("/logout", self.logout),
                Route("/session", self.session),
                Route("/gate/owner", self.owner_gate),
                Route("/health", self.health),
                Route("/logo.png", logo),
                *oauth_routes(self.config, self.store, self.oauth),
                *admin_routes(self.config, self.store, self.oauth, self.app_transport),
                *pin_routes(self.config, self.store),
            ]
        )


def create_app(
    config: AuthConfig,
    store: SessionStore,
    google: GoogleSignIn,
    oauth: OAuthStore,
    app_transport: httpx.AsyncBaseTransport | None = None,
) -> Starlette:
    return SignOn(config, store, google, oauth, app_transport).app()
