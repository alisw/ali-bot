"""The install page of the ali-ci MCP server: how to connect Claude Code, Codex
and OpenCode to it. Served without auth at <public URL>/install (mcp_server.py,
INSTALL_PATH), so the maintainer can hand people one link.

One self-contained HTML page: no scripts, no external CSS or fonts, light and
dark through prefers-color-scheme. Everything variable comes from the server's
configuration (render()'s arguments), the tool list from the tools the server
registered, so the page cannot drift from what the server does. It shows only
what any client already sees: the public URL, the issuer, the public OAuth
client id (a PKCE client without a secret), its callback port and the role.

Harness syntax checked on 2026-12-01 against:
  Claude Code  https://code.claude.com/docs/en/mcp
  Codex        https://learn.chatgpt.com/docs/extend/mcp?surface=cli
               https://learn.chatgpt.com/codex/config-file/config-reference
  OpenCode     https://opencode.ai/docs/mcp-servers/ (V2; V1 has no callback port)
"""

from __future__ import annotations

import re
from html import escape
from urllib.parse import urlsplit

CSS = """
:root{color-scheme:light dark;--bg:#fff;--fg:#1b1f24;--mute:#57606a;--line:#d0d7de;
--code:#f3f5f7;--accent:#0b62c4;--warn:#fff4d6;--warnline:#e0b84c}
@media (prefers-color-scheme:dark){:root{--bg:#0f1216;--fg:#e2e6ea;--mute:#9aa4ae;
--line:#30363d;--code:#1a1f26;--accent:#6cb0ff;--warn:#2b2412;--warnline:#8a6d1f}}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--fg);
font:16px/1.55 system-ui,-apple-system,"Segoe UI",Roboto,sans-serif}
main{max-width:52rem;margin:0 auto;padding:1.5rem 1rem 4rem}
h1{font-size:1.7rem;margin:.2rem 0 .4rem}
h2{font-size:1.3rem;margin:2.4rem 0 .6rem;padding-top:.6rem;border-top:1px solid var(--line)}
h3{font-size:1.05rem;margin:1.4rem 0 .4rem}
a{color:var(--accent)}
p,ul,ol{margin:.5rem 0}
li{margin:.2rem 0}
code{font:.9em/1.4 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;background:var(--code);
padding:.1em .3em;border-radius:4px;overflow-wrap:anywhere}
pre{background:var(--code);border:1px solid var(--line);border-radius:6px;padding:.7rem .9rem;
overflow-x:auto;margin:.5rem 0}
pre code{background:none;padding:0;overflow-wrap:normal;white-space:pre}
.lead{color:var(--mute);margin-top:0}
.url{font-size:1.1rem}
.note{background:var(--warn);border-left:4px solid var(--warnline);padding:.5rem .8rem;border-radius:4px}
table{border-collapse:collapse;width:100%;font-size:.95rem}
td,th{border-bottom:1px solid var(--line);padding:.35rem .4rem;text-align:left;vertical-align:top}
td:first-child{white-space:nowrap}
nav ul{padding-left:1.2rem}
"""


def _summary(description: str | None) -> str:
    """A tool's first sentence: its docstring's opening, whitespace collapsed."""
    text = re.sub(r"\s+", " ", (description or "").split("\n\n")[0]).strip()
    m = re.search(r"^(.+?[.:])(\s|$)", text)
    return (m.group(1) if m else text).rstrip(":.") + "."


def _pre(text: str) -> str:
    return f"<pre><code>{escape(text.strip())}</code></pre>"


def render(public_url: str, tools: list[tuple[str, str | None]], *, issuer: str | None = None,
           client_id: str | None = None, callback_port: int | None = None, role: str | None = None,
           static_tokens: bool = False, name: str = "ali-ci") -> str:
    """The page. tools: (name, description) as the server registered them.
    With issuer (CERN SSO on), the OAuth instructions; with static_tokens, the
    bearer-token ones for automation."""
    u, e = public_url, escape
    sso = bool(issuer and client_id and callback_port)
    cb = f"http://localhost:{callback_port}/callback"
    parts = urlsplit(u)
    prm = f"{parts.scheme}://{parts.netloc}/.well-known/oauth-protected-resource{parts.path.rstrip('/')}"
    rows = "\n".join(f"<tr><td><code>{e(n)}</code></td><td>{e(_summary(d))}</td></tr>" for n, d in tools)
    out = [f"""<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Connect to ali-ci</title>
<meta name="description" content="How to connect Claude Code, Codex and OpenCode to the ALICE ali-ci MCP server.">
<style>{CSS}</style></head>
<body><main>
<h1>Connect to ali-ci</h1>
<p class="lead">The ALICE MCP server for commit, pull request and CI failure history</p>
<p>ali-ci answers questions such as "when and why did X change", "has this CI error been seen before"
and "is this failure my PR's fault". It searches the history of the main ALICE repositories
(AliceO2, O2Physics, O2DPG, alidist, ali-bot), their pull requests and their CI build logs, and it
is rebuilt from GitHub every hour. Everything is read-only. Your coding assistant reaches it over
MCP (Streamable HTTP) at:</p>
<p class="url"><code>{e(u)}</code></p>"""]
    if sso:
        out.append(f"""<p><strong>Who can use it:</strong> anyone with a CERN account who is an ALICE member
(the <code>{e(role or "alice-member")}</code> role). You sign in with CERN SSO in your browser; the
assistant keeps the token and refreshes it.</p>""")
    else:
        out.append("<p><strong>Who can use it:</strong> holders of an access token from the maintainer "
                   "(see <a href=\"#token\">Automation</a>).</p>")
    out.append("""<nav><ul>
<li><a href="#claude-code">Claude Code</a></li>
<li><a href="#codex">OpenAI Codex CLI</a></li>
<li><a href="#opencode">OpenCode</a></li>
<li><a href="#remote">On a remote machine (SSH)</a></li>
<li><a href="#troubleshooting">Troubleshooting</a></li>""")
    if static_tokens:
        out.append('<li><a href="#token">Automation (static token)</a></li>')
    out.append('<li><a href="#tools">Tools</a></li></ul></nav>')

    if sso:
        out.append(f"""<p>The same on Linux and macOS. Each assistant needs the same three settings, which
CERN SSO requires because it does not let clients register themselves:</p>
<ul>
<li>OAuth client id <code>{e(client_id)}</code> (a public client: there is no secret);</li>
<li>callback <code>{e(cb)}</code>, so port <code>{callback_port}</code> must be free on your machine during the login;</li>
<li>scope <code>openid</code>.</li>
</ul>

<h2 id="claude-code">Claude Code</h2>
<p>Add the server once for all your projects (<code>--scope user</code>; stored in
<code>~/.claude.json</code>):</p>
{_pre(f"claude mcp add --transport http --scope user --client-id {client_id} --callback-port {callback_port} {name} {u}")}
<p>Leave out <code>--scope user</code> to add it to the current project only (also in
<code>~/.claude.json</code>), or use <code>--scope project</code> to share it with a repository
through its <code>.mcp.json</code>. The same entry as JSON, for <code>.mcp.json</code> or
<code>claude mcp add-json {name} '&lt;json&gt;'</code>:</p>
{_pre(f'{{"type": "http", "url": "{u}", "oauth": {{"clientId": "{client_id}", "callbackPort": {callback_port}}}}}')}
<p><strong>Log in:</strong> run <code>/mcp</code> in a Claude Code session, pick <code>{name}</code> and
authenticate, or from the shell:</p>
{_pre(f"claude mcp login {name}")}
<p>Your browser opens the CERN login page.</p>
<p><strong>Check:</strong> <code>claude mcp list</code> shows <code>{name}</code> as connected, and
<code>claude mcp get {name}</code> shows the OAuth client id. Then ask Claude to "call
<code>index_status</code> on {name}". To sign in again: <code>claude mcp logout {name}</code>.</p>

<h2 id="codex">OpenAI Codex CLI</h2>
<p>Add this to <code>~/.codex/config.toml</code> (or a project's <code>.codex/config.toml</code>):</p>
{_pre(f'''[mcp_servers.{name}]
url = "{u}"
scopes = ["openid"]

[mcp_servers.{name}.oauth]
client_id = "{client_id}"
callback_url = "{cb}"
callback_port = {callback_port}''')}
<p class="note">Use the file, not <code>codex mcp add --oauth-client-id</code>: that command saves
Codex's default callback (<code>http://127.0.0.1/callback</code> on a random port), which CERN SSO
does not accept for this client. <code>callback_url</code> and <code>callback_port</code> must name the
same port.</p>
<p><strong>Log in:</strong></p>
{_pre(f"codex mcp login {name}")}
<p><strong>Check:</strong> <code>codex mcp list</code>, or <code>/mcp</code> in the Codex TUI, lists
<code>{name}</code>; then ask Codex to "call <code>index_status</code> on {name}".</p>

<h2 id="opencode">OpenCode</h2>
<p>OpenCode 2 is needed: OpenCode 1 cannot fix the callback port, so CERN SSO refuses its login.
Add this to <code>~/.config/opencode/opencode.json</code> for every project, or to a project's
<code>opencode.json</code>:</p>
{_pre(f'''{{
  "$schema": "https://opencode.ai/config.json",
  "mcp": {{
    "servers": {{
      "{name}": {{
        "type": "remote",
        "url": "{u}",
        "oauth": {{
          "client_id": "{client_id}",
          "scope": "openid",
          "callback_port": {callback_port},
          "redirect_uri": "{cb}"
        }}
      }}
    }}
  }}
}}''')}
<p>If the file already has an <code>"mcp"</code> section, add the <code>"{name}"</code> entry under its
<code>"servers"</code>.</p>
<p><strong>Log in:</strong> run <code>/mcps</code> in OpenCode, select <code>{name}</code> and sign in, or:</p>
{_pre(f"opencode mcp auth {name}")}
<p><strong>Check:</strong> <code>opencode mcp list</code> shows <code>{name}</code> connected; then ask
OpenCode to "call <code>index_status</code> on {name}". To sign in again:
<code>opencode mcp logout {name}</code>.</p>

<h2 id="remote">On a remote machine (SSH)</h2>
<p>The login ends with your browser calling <code>{e(cb)}</code>, which must reach the machine where the
assistant runs. When it runs on a remote Linux machine, forward the port when you connect, then open
the login link it prints in your local browser:</p>
{_pre(f"ssh -L {callback_port}:localhost:{callback_port} <remote-host>")}
<p>Without the tunnel, Codex (<code>codex mcp login {name} --no-browser</code>) and OpenCode accept
the address of the page that failed to load, pasted back into the terminal. The login is needed once:
the assistant refreshes the token afterwards.</p>

<h2 id="troubleshooting">Troubleshooting</h2>
<ul>
<li><strong>"Invalid parameter: redirect_uri" on the CERN page.</strong> The callback is not exactly
<code>{e(cb)}</code>: check the port, and that it says <code>localhost</code>, not
<code>127.0.0.1</code>. Claude Code 2.1.229 sent <code>127.0.0.1</code>; update it.</li>
<li><strong>The login hangs or fails to listen.</strong> Port {callback_port} is in use, often by
another assistant's unfinished login. Find it with <code>lsof -i :{callback_port}</code> (Linux and
macOS), end it, and log in again.</li>
<li><strong>403 "lacks the '{e(role or "alice-member")}' role".</strong> The CERN login worked, but
your account is not an ALICE member. Once you are in the ALICE members' e-group, log out and in again.</li>
<li><strong>401 after a while.</strong> The CERN session behind the token expired: log in again
(<code>/mcp</code>, <code>codex mcp login {name}</code>, <code>opencode mcp auth {name}</code>).</li>
<li><strong>The connection times out.</strong> If <code>curl -s {e(prm)}</code>
does not answer either, the server is not reachable from your network: try from inside CERN or
through the CERN VPN.</li>
<li><strong>The browser does not open.</strong> Copy the link the assistant prints into a browser
yourself; on Linux, a browser opens only if <code>xdg-open</code> works in that session.</li>
</ul>""")
    else:
        out.append("".join(f'<h2 id="{i}">{t}</h2>\n<p>With the token as below, under '
                           f'<a href="#token">Automation</a>.</p>\n' for i, t in
                           (("claude-code", "Claude Code"), ("codex", "OpenAI Codex CLI"), ("opencode", "OpenCode")))
                   + '<h2 id="remote">On a remote machine (SSH)</h2>\n<p>No login: the token works anywhere.</p>\n'
                   '<h2 id="troubleshooting">Troubleshooting</h2>\n<p>401: the token is missing, wrong or revoked.</p>')

    if static_tokens or not sso:
        out.append(f"""<h2 id="token">Automation (static token)</h2>
<p>For CI jobs and scripts, where nobody can log in, the maintainer can issue a token. Keep it in an
environment variable, here <code>ALI_CI_TOKEN</code>, not in a file you share.</p>
<h3>Claude Code</h3>
{_pre(f'claude mcp add --transport http {name} {u} --header "Authorization: Bearer $ALI_CI_TOKEN"')}
<p>The shell expands the variable: the token is then stored in <code>~/.claude.json</code>.</p>
<h3>Codex</h3>
{_pre(f'''[mcp_servers.{name}]
url = "{u}"
bearer_token_env_var = "ALI_CI_TOKEN"''')}
<h3>OpenCode</h3>
{_pre(f'''"{name}": {{
  "type": "remote",
  "url": "{u}",
  "headers": {{ "Authorization": "Bearer {{env:ALI_CI_TOKEN}}" }},
  "oauth": false
}}''')}""")

    out.append(f"""<h2 id="tools">Tools</h2>
<p>All read-only. Your assistant picks them itself; you can also name one in your question.</p>
<table><tbody>
{rows}
</tbody></table>
</main></body></html>
""")
    return "\n".join(out)
