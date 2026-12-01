"""The install page of mcp_server.py (<public URL>/install, install_page.py).

    python test/install_page_test.py

Needs no store: the server serves the page and lists its tools before any
snapshot has landed. Starts the fake issuer of sso_test.py and two servers:
"SSO only" behind the public URL (as on Nomad: tokens file and SSO) and
"tokens only". Checks that the page needs no token, is self-contained HTML,
names the public URL, the client id, the callback and every registered tool,
has each harness's section, leaks nothing internal, and that a browser opening
the MCP URL is sent to it, while /mcp, the RFC 9728 metadata and the 401 that
starts an OAuth login are unchanged.
"""
import asyncio
import hashlib
import html
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import httpx
from mcp import Client
from mcp.client.streamable_http import streamable_http_client

HERE = Path(__file__).resolve().parent
SERVER = HERE.parent / "mcp_server.py"
sys.path.insert(0, str(HERE))
from fake_oidc import FakeIssuer  # noqa: E402

PUBLIC = "https://ali-ci.cern.ch/mcp"
INIT = {"jsonrpc": "2.0", "id": 1, "method": "initialize",
        "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "t", "version": "0"}}}
ACCEPT = {"Accept": "application/json, text/event-stream"}
BROWSER = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
failures = []


def check(cond, what):
    print(("ok   " if cond else "FAIL ") + what)
    if not cond:
        failures.append(what)


def free_port():
    import socket
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def start(work, name, env):
    port = free_port()
    p = subprocess.Popen([sys.executable, str(SERVER), "--http", "--port", str(port)],
                         env=env, stderr=open(work / f"{name}.log", "w"))
    base = f"http://127.0.0.1:{port}"
    for _ in range(150):  # no store: /healthz stays 503, the page answers
        if p.poll() is not None:
            break
        try:
            httpx.get(base + "/healthz")
            break
        except httpx.HTTPError:
            time.sleep(0.2)
    return p, base


async def tool_names(base, token):
    async with httpx.AsyncClient(headers={"Authorization": f"Bearer {token}"}) as http:
        async with Client(streamable_http_client(base + "/mcp", http_client=http)) as c:
            return sorted(t.name for t in (await c.list_tools()).tools)


async def main():
    work = Path(tempfile.mkdtemp(prefix="coco-install-"))
    (work / "bucket").mkdir()
    iss = FakeIssuer().start()
    tok_file = work / "tokens.json"
    tok_file.write_text(json.dumps({"ci-bot": hashlib.sha256(b"s3cret").hexdigest()}))
    env = dict(os.environ, COCO_STORE=f"file://{work}/bucket", COCO_CACHE=str(work / "cache"),
               OPENAI_API_BASE="http://127.0.0.1:9/v1", OPENAI_API_KEY="fake", PYTHONUNBUFFERED="1")
    sso = dict(OIDC_ISSUER=iss.issuer, OIDC_AUDIENCE="cocoindex-test", OIDC_REQUIRED_ROLE="alice-member",
               OIDC_CLIENT_ID="ali-ci-mcp", OIDC_CALLBACK_PORT="33418", MCP_PUBLIC_URL=PUBLIC,
               MCP_ALLOWED_HOSTS="ali-ci.cern.ch", MCP_TOKENS_FILE=str(tok_file))
    procs = []
    try:
        p, base = start(work, "sso", dict(env, **sso))
        procs.append(p)
        r = httpx.get(base + "/mcp/install")
        page = r.text
        check(r.status_code == 200, f"[sso] /mcp/install answers without a token ({r.status_code})")
        check(r.headers.get("content-type", "").startswith("text/html"), "[sso] it is text/html")
        check("default-src 'none'" in r.headers.get("content-security-policy", ""), "[sso] with a no-script CSP")
        check(httpx.get(base + "/mcp/install", headers={"Host": "elsewhere.example"}).status_code == 200,
              "[sso] the page is not behind the MCP Host check (it is public anyway)")
        check(page.lstrip().lower().startswith("<!doctype html>") and "</html>" in page, "[sso] a whole HTML document")
        check(not re.search(r"<script|<link|src=|@import|url\(", page, re.I),
              "[sso] self-contained: no scripts, no external CSS, fonts or images")
        check("prefers-color-scheme:dark" in page and 'name="viewport"' in page, "[sso] dark mode and mobile viewport")
        check(PUBLIC in page and "http://127.0.0.1" not in page.replace("http://127.0.0.1/callback", ""),
              "[sso] shows the public URL, not the address the request came in on")
        for sec in ("claude-code", "codex", "opencode", "remote", "troubleshooting", "tools", "token"):
            check(f'id="{sec}"' in page, f"[sso] section #{sec}")
        for snippet in (f"claude mcp add --transport http --scope user --client-id ali-ci-mcp --callback-port 33418 "
                        f"ali-ci {PUBLIC}", "claude mcp login ali-ci",
                        "[mcp_servers.ali-ci.oauth]", 'client_id = "ali-ci-mcp"',
                        'callback_url = "http://localhost:33418/callback"', "callback_port = 33418",
                        "codex mcp login ali-ci", '"redirect_uri": "http://localhost:33418/callback"',
                        '"oauth": {"clientId": "ali-ci-mcp", "callbackPort": 33418}',
                        "opencode mcp auth ali-ci", "index_status", "alice-member",
                        "https://ali-ci.cern.ch/.well-known/oauth-protected-resource/mcp"):
            check(snippet in html.unescape(page), f"[sso] page has {snippet!r}")
        low = page.lower()
        bad = [w for w in ("vault", "nomad", "consul", "s3cret", "client_secret", "aigw", "alice-cocoindex",
                           "traefik", "/secrets", iss.issuer.split("//")[1]) if w in low]
        check(not bad, f"[sso] nothing internal on the page: {bad}")

        names = await tool_names(base, iss.mint())
        missing = [n for n in names if f"<code>{n}</code></td>" not in page]
        check(len(names) >= 10 and not missing, f"[sso] every registered tool listed ({len(names)}; missing {missing})")

        # A browser at the MCP URL is sent to the page; MCP clients are not.
        r = httpx.get(base + "/mcp", headers={"Accept": BROWSER})
        check(r.status_code == 302 and r.headers.get("location") == PUBLIC + "/install",
              f"[sso] a browser at /mcp goes to the page ({r.status_code} {r.headers.get('location')})")
        r = httpx.get(base + "/mcp", headers={"Accept": "text/event-stream"})
        check(r.status_code == 401 and "resource_metadata=" in r.headers.get("www-authenticate", ""),
              "[sso] an MCP client's GET /mcp still gets the 401 that starts the OAuth login")
        r = httpx.post(base + "/mcp", json=INIT, headers=ACCEPT)
        check(r.status_code == 401 and r.headers.get("www-authenticate") ==
              'Bearer resource_metadata="https://ali-ci.cern.ch/.well-known/oauth-protected-resource/mcp"',
              "[sso] POST /mcp without a token: 401 pointing at the metadata, as before")
        r = httpx.post(base + "/mcp", json=INIT, headers=dict(ACCEPT, Authorization=f"Bearer {iss.mint()}",
                                                                Host="ali-ci.cern.ch"))
        check(r.status_code == 200, f"[sso] POST /mcp with a member's token: 200 ({r.status_code})")
        r = httpx.post(base + "/mcp/install", json=INIT, headers=ACCEPT)
        check(r.status_code == 405, f"[sso] the page is GET only ({r.status_code})")
        r = httpx.get(base + "/.well-known/oauth-protected-resource/mcp")
        check(r.status_code == 200 and r.json()["resource"] == PUBLIC, "[sso] RFC 9728 metadata unchanged")

        # Tokens only: no OAuth instructions, the token ones instead; URL from the request.
        p, base2 = start(work, "tokens", dict(env, MCP_TOKENS_FILE=str(tok_file)))
        procs.append(p)
        r = httpx.get(base2 + "/mcp/install")
        check(r.status_code == 200 and f"{base2}/mcp" in r.text and "--client-id" not in r.text
              and "bearer_token_env_var" in r.text, "[tokens] page answers, URL from the request, token setup only")
        r = httpx.get(base2 + "/mcp", headers={"Accept": BROWSER})
        check(r.status_code == 302 and r.headers.get("location") == "/mcp/install",
              "[tokens] a browser at /mcp goes to the page")
        check(httpx.post(base2 + "/mcp", json=INIT, headers=ACCEPT).status_code == 401,
              "[tokens] /mcp still needs a token")
        r = httpx.post(base2 + "/mcp", json=INIT, headers=dict(ACCEPT, Authorization="Bearer s3cret"))
        check(r.status_code == 200, "[tokens] /mcp with the token: 200")

        if len(sys.argv) > 1:  # save the page as served, for a look in a browser
            Path(sys.argv[1]).write_text(page)
    finally:
        for p in procs:
            p.terminate()
            p.wait()
        iss.stop()
    print(f"\n{len(failures)} failure(s)")
    sys.exit(1 if failures else 0)


asyncio.run(main())
