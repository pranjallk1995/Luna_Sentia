"""The small HTML pages and form parsing shared by the service's routes."""

from __future__ import annotations

import html
from pathlib import Path
from urllib.parse import parse_qsl

from starlette.requests import Request
from starlette.responses import FileResponse, HTMLResponse, Response

from app.config import AuthConfig

LOGO = Path(__file__).parent / "static" / "logo.png"

# The Luna apps' dark, monochrome look (UI_STYLE_GUIDE.md), so these pages feel like part of them.
STYLE = """
*{box-sizing:border-box}
body{margin:0;min-height:100vh;display:grid;place-items:center;padding:24px 16px;color:#f5f5f5;color-scheme:dark;
 font:14px/1.55 "Source Code Pro",ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;
 background:radial-gradient(circle at 82% -10%,rgba(255,255,255,.07),transparent 30rem) fixed,#111}
main{width:100%;min-width:0;max-width:28rem;padding:28px 24px;border:1px solid rgba(255,255,255,.14);border-radius:16px;
 background:rgba(255,255,255,.055);box-shadow:0 20px 60px rgba(0,0,0,.35);overflow-wrap:anywhere}
main.wide{max-width:54rem}
.mark{display:block;width:5.75rem;height:4.5rem;margin:0 auto 10px;object-fit:contain}
h1{margin:0 0 14px;text-align:center;font-size:1.25rem}
h2{margin:28px 0 4px;font-size:1rem}
p{margin:0 0 14px;color:#d4d4d4;font-size:.82rem}
main:not(.wide) .body{text-align:center;color:#d4d4d4;font-size:.82rem}
.muted{color:#a3a3a3;font-size:.76rem}
a{color:#f5f5f5}
form{margin:0}
button,.button{display:inline-flex;align-items:center;justify-content:center;min-height:2.4rem;padding:.4rem .9rem;
 border:1px solid rgba(255,255,255,.14);border-radius:.5rem;background:rgba(255,255,255,.07);color:#f5f5f5;font:inherit;
 font-size:.8rem;font-weight:600;text-decoration:none;white-space:nowrap;cursor:pointer}
button:hover,.button:hover{background:rgba(255,255,255,.12)}
:focus-visible{outline:2px solid rgba(255,255,255,.6);outline-offset:2px}
.primary{border-color:#f5f5f5;background:#f5f5f5;color:#111}
.primary:hover{background:#e5e5e5}
.danger{border-color:rgba(251,113,133,.45);color:#fb7185}
td .actions{flex-wrap:nowrap}
.actions{display:flex;flex-wrap:wrap;gap:.5rem;align-items:center}
.choices{display:flex;gap:.5rem;margin-top:18px;justify-content:center}
.choices>*{flex:1;min-height:2.65rem}
.scroll{overflow-x:auto;border:1px solid rgba(255,255,255,.14);border-radius:12px}
table{width:100%;border-collapse:collapse;font-size:.82rem}
th,td{padding:.6rem .9rem;border-bottom:1px solid rgba(255,255,255,.08);text-align:left;white-space:nowrap}
tr:last-child td{border-bottom:0}
th{color:#a3a3a3;font-size:.72rem;font-weight:500}
.add{display:flex;flex-wrap:wrap;gap:.5rem;margin-top:12px}
.add input[type=email]{flex:1 1 16rem;min-width:0;min-height:2.4rem;padding:.4rem .75rem;border:1px solid rgba(255,255,255,.14);
 border-radius:.5rem;background:rgba(0,0,0,.25);color:#f5f5f5;font:inherit;font-size:.82rem}
.apps{display:grid;grid-template-columns:repeat(auto-fill,minmax(15rem,1fr));gap:.5rem}
.app{display:flex;align-items:center;justify-content:space-between;gap:.75rem;padding:.35rem .5rem .35rem .9rem;
 border:1px solid rgba(255,255,255,.14);border-radius:12px;font-size:.84rem}
.switch{gap:.6rem;border-color:transparent;background:none;color:#a3a3a3;font-size:.76rem;font-weight:400}
.switch i{position:relative;width:2.25rem;height:1.25rem;border:1px solid rgba(255,255,255,.34);border-radius:999px}
.switch i::after{content:"";position:absolute;top:2px;left:2px;width:.875rem;height:.875rem;border-radius:50%;background:#a3a3a3}
.switch[aria-checked=true]{color:#f5f5f5}
.switch[aria-checked=true] i{border-color:#f5f5f5;background:#f5f5f5}
.switch[aria-checked=true] i::after{left:auto;right:2px;background:#111}
dl{display:grid;grid-template-columns:max-content minmax(0,1fr);margin:0 0 14px;padding:4px 14px;
 border:1px solid rgba(255,255,255,.14);border-radius:12px;text-align:left;font-size:.8rem}
dt,dd{margin:0;padding:.5rem 0;border-bottom:1px solid rgba(255,255,255,.08)}
dt{padding-right:1.25rem;color:#a3a3a3}
dt:last-of-type,dd:last-of-type{border-bottom:0}
dd small{display:block;color:#a3a3a3;font-size:.72rem}
footer{margin-top:22px;color:#a3a3a3;font-size:.72rem;text-align:center}
"""


def page(title: str, message: str, status: int = 200, wide: bool = False) -> HTMLResponse:
    """A card with the Luna logo; ``message`` is HTML, and ``wide`` makes room for tables."""
    return HTMLResponse(
        "<!doctype html><html lang='en'><meta charset='utf-8'><meta name='viewport' content='width=device-width,initial-scale=1'>"
        f"<title>{html.escape(title)}</title><link rel='icon' href='/logo.png'><style>{STYLE}</style>"
        # Cloudflare would otherwise hide email addresses behind a script on these pages.
        f"<body><main{' class=wide' if wide else ''}><!--email_off--><img class='mark' src='/logo.png' alt=''>"
        f"<h1>{html.escape(title)}</h1><div class='body'>{message}</div><!--/email_off-->"
        f"<footer>{AuthConfig.BRAND}</footer></main></body></html>",
        status_code=status,
    )


async def logo(request: Request) -> Response:
    return FileResponse(LOGO, headers={"Cache-Control": "public, max-age=86400"})


async def form_fields(request: Request) -> dict[str, str]:
    """An URL-encoded form body as a dict."""
    return dict(parse_qsl((await request.body()).decode(), keep_blank_values=True))
