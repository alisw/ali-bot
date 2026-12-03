"""Without a JAliEn token yet, the proxy still serves routes, with no client certificate.

With `alien_token` configured, rebuild_tls() used to create the upstream HTTP
client only after the first successful mint. Until then every route answered
503 "TLS certificate not provisioned" -- GitHub and S3 too, although they
authenticate with injected headers and never needed a client certificate. On
aligpuci (2026-12-03) jcentral was first unreachable over three of its IPv6
addresses and then answered HTTP 401 to the host certificate, and each time
the worker could not even list its pull requests.

Now, while no token is held, the proxy serves upstreams with a context that
verifies the server and carries NO client certificate -- never the long-lived
host certificate -- and switches to the token context as soon as a mint
succeeds. A failed re-mint with a token already held still keeps that token.
The mint itself races IPv4 and IPv6 (happy eyeballs), so one dead address no
longer uses up the whole open_timeout.
"""
import asyncio
import ssl
import sys
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import security_proxy as sp  # noqa: E402

failures = []


def check(label, got, want):
    ok = got == want
    if not ok:
        failures.append(f"{label}: got {got!r}, want {want!r}")
    print(f"  {'ok  ' if ok else 'FAIL'} {label}")


# Module globals the scenarios patch; restored after each, since run_all.py
# imports every test module into one interpreter.
_GLOBALS = ("ALIEN_TOKEN", "ALIEN_TOKEN_PEMS", "APP_ARGS", "http_client", "ssl_ctx",
            "_client_is_fallback", "build_ssl_context", "mint_alien_token",
            "_load_pem_into_context")

SOURCE_CTX = ssl.create_default_context()  # stands for the host-cert context


def scenario(fn):
    saved = {name: getattr(sp, name) for name in _GLOBALS}
    sp.ALIEN_TOKEN = {"endpoint": "wss://jcentral.invalid:8097/websocket/json"}
    sp.ALIEN_TOKEN_PEMS = None
    sp.APP_ARGS = SimpleNamespace(cafile=None)
    sp.http_client = None
    sp.ssl_ctx = None
    sp._client_is_fallback = False
    sp.build_ssl_context = lambda args: SOURCE_CTX
    sp._load_pem_into_context = lambda ctx, cert, key: None
    try:
        asyncio.run(fn())
    finally:
        client = sp.http_client
        if client is not None and client is not saved["http_client"]:
            asyncio.run(client.aclose())
        for name, value in saved.items():
            setattr(sp, name, value)


async def mint_fails(ctx):
    raise TimeoutError("timed out during opening handshake")


async def mint_works(ctx):
    return "TOKENCERT", "TOKENKEY"


async def first_mint_fails():
    sp.mint_alien_token = mint_fails
    ok = await sp.rebuild_tls()
    check("a failed first mint reports failure", ok, False)
    check("... but routes get a client anyway", sp.http_client is not None, True)
    check("... marked as the fallback", sp._client_is_fallback, True)
    check("... never the host-certificate context", sp.ssl_ctx is SOURCE_CTX, False)
    first = sp.http_client
    await sp.rebuild_tls()
    check("another failure keeps the same fallback client", sp.http_client is first, True)


async def mint_recovers():
    sp.mint_alien_token = mint_fails
    await sp.rebuild_tls()
    fallback = sp.http_client
    sp.mint_alien_token = mint_works
    ok = await sp.rebuild_tls()
    check("a later successful mint reports success", ok, True)
    check("... replaces the fallback client", sp.http_client is not fallback, True)
    check("... which is no longer the fallback", sp._client_is_fallback, False)
    check("... and the token is held", sp.ALIEN_TOKEN_PEMS, ("TOKENCERT", "TOKENKEY"))


async def token_held_then_mint_fails():
    sp.mint_alien_token = mint_works
    await sp.rebuild_tls()
    with_token = sp.http_client
    sp.mint_alien_token = mint_fails
    ok = await sp.rebuild_tls()
    check("a failed re-mint with a token held reports failure", ok, False)
    check("... and keeps the token client", sp.http_client is with_token, True)
    check("... not falling back", sp._client_is_fallback, False)


async def slot_not_provisioned():
    def unavailable(args):
        raise sp.SlotUnavailable("grid-cert")
    sp.build_ssl_context = unavailable
    await sp.rebuild_tls()
    check("cert slot not provisioned, alien_token: routes served", sp.http_client is not None, True)
    check("... without a client certificate", sp._client_is_fallback, True)


async def slot_not_provisioned_without_alien_token():
    def unavailable(args):
        raise sp.SlotUnavailable("grid-cert")
    sp.build_ssl_context = unavailable
    sp.ALIEN_TOKEN = None
    await sp.rebuild_tls()
    check("cert slot not provisioned, no alien_token: unchanged, no client",
          sp.http_client is None, True)


async def mint_races_addresses():
    seen = {}

    class FakeWS:
        async def __aenter__(self):
            return self

        async def __aexit__(self, *exc):
            return False

        async def send(self, data):
            pass

        async def recv(self):
            return '{"results": [{"tokencert": "C", "tokenkey": "K"}]}'

    def fake_connect(uri, **kwargs):
        seen.update(kwargs)
        return FakeWS()

    real = sp.websockets.connect
    sp.websockets.connect = fake_connect
    try:
        got = await sp.mint_alien_token(SOURCE_CTX)
    finally:
        sp.websockets.connect = real
    check("the mint still returns the token", got, ("C", "K"))
    check("the mint races IPv4 and IPv6", "happy_eyeballs_delay" in seen, True)


def run():
    failures.clear()
    saved_mint = sp.mint_alien_token
    scenario(first_mint_fails)
    scenario(mint_recovers)
    scenario(token_held_then_mint_fails)
    scenario(slot_not_provisioned)
    scenario(slot_not_provisioned_without_alien_token)
    sp.mint_alien_token = saved_mint
    scenario(mint_races_addresses)
    return failures


if __name__ == "__main__":
    print(__doc__.splitlines()[0])
    bad = run()
    print(f"{'FAILED' if bad else 'passed'}: {len(bad)} failure(s)")
    sys.exit(1 if bad else 0)
