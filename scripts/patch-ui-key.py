#!/usr/bin/env python3
"""Make the chat UI's /v1 proxy authenticate for a browser that is not on this box.

The bug this fixes
------------------
`ui/server.py` injects the gateway key in exactly one place, `_session_auth_header()`,
and that function returns None unless *all* of these hold:

  * the TCP peer is loopback          (`_peer_local()` - the address, not a header)
  * the Host header is 127.0.0.1 / localhost
  * the request carries the per-process `colibri_ui` session cookie

A browser that reaches the UI through Docker's port mapping arrives with the
bridge gateway as its peer (172.x.x.x), a Cloudflare tunnel arrives from
cloudflared, a reverse proxy arrives from the proxy. None of them is loopback,
so the proxy forwards `/v1/models` with no Authorization header, the gateway
answers 401, `refreshNow()` catches it, sets `online=false`, and the header
renders "No model / engine not reachable" - while

    curl -H "Authorization: Bearer $API_KEY" http://host:8000/v1/models

answers perfectly, because that request carries the key itself.

What it changes
---------------
One `elif` in the gateway branch of `Handler._proxy`. When the gateway has a key
(`COLI_API_KEY`) and the incoming request brings no *gateway* credential,
inject `Authorization: Bearer <key>` server-side.

"Gateway credential" is the subtle part. A `Basic` Authorization is not one: it
is the login proxy's (Caddy's), and it is on EVERY request once the UI sits
behind that proxy. The first version of this patch treated any Authorization
header as the caller's own and stepped aside - so Caddy's `Basic` was forwarded
to the gateway, which compares it to `Bearer <key>`, answers 401, and the page
renders "engine not reachable" again. `Basic` is therefore stripped and
replaced; only a `Bearer`/`x-api-key` is honoured as the caller's own, which is
the case this was written for (someone pasting a key into the UI's Settings).

The key never reaches the browser: it is not in the page, not in localStorage,
not in a response header. The UI becomes an authenticated front door to the
gateway, which is what a web UI is for. Consequence to be honest about: whoever
can open the UI can use the model, so expose 8790 only where you mean to (put
Cloudflare Access in front of a public tunnel, or keep 8790 on the LAN and
publish only 8000).

Idempotent: the inserted block carries a marker; a second run is a no-op.
Loud on drift: if neither the exact anchor nor a line-scan fallback matches,
exit 3 instead of shipping a UI that cannot authenticate.
"""

import pathlib
import sys

MARKER = "# colibri-local: inject the gateway key for remote browsers"

# Verbatim from ui/server.py, 8-space indent inside Handler._proxy.
ANCHOR = (
    "        if is_gateway:\n"
    "            auth = self._session_auth_header()\n"
    "            if auth:\n"
    '                headers["Authorization"] = auth\n'
)

# `Basic` is the login proxy's credential, not the gateway's - it must be
# replaced, not respected. Anything else that looks like a real credential
# (Bearer, x-api-key) is the caller's own and is left alone.
_GATEWAY_CRED = (
    'k.lower() == "x-api-key" and v\n'
    '                    or (k.lower() == "authorization" and v\n'
    '                        and not v.lower().startswith("basic "))'
)

BODY = (
    "            elif self.api_key and not any(\n"
    "                    " + _GATEWAY_CRED + "\n"
    "                    for k, v in headers.items()):\n"
    "                " + MARKER + "\n"
    '                headers["Authorization"] = "Bearer " + self.api_key\n'
)


def by_anchor(src):
    """Exact textual replace. Preferred: unambiguous, and it proves the shape."""
    if ANCHOR not in src:
        return None
    return src.replace(ANCHOR, ANCHOR + BODY, 1)


def by_line_scan(src):
    """Fallback for upstream reformatting: find the is_gateway branch, then the
    first `headers["Authorization"] = auth` inside it, and insert after it.

    The elif must line up with the `if auth:` that guards that assignment, i.e.
    four spaces less than the assignment itself."""
    lines = src.splitlines(keepends=True)
    start = None
    for i, line in enumerate(lines):
        if line.strip() == "if is_gateway:":
            start = i
            break
    if start is None:
        return None

    base = len(lines[start]) - len(lines[start].lstrip())

    assign = None
    for j in range(start + 1, min(start + 40, len(lines))):
        stripped = lines[j].strip()
        if stripped == 'headers["Authorization"] = auth':
            assign = j
            break
        # A non-blank line at or below the branch's own indent means we have left
        # the block - the assignment we want is not in it.
        if stripped:
            depth = len(lines[j]) - len(lines[j].lstrip())
            if depth <= base:
                return None
    if assign is None:
        return None

    indent = len(lines[assign]) - len(lines[assign].lstrip())
    elif_indent = " " * (indent - 4)
    body_indent = " " * indent
    inner = body_indent + "    "
    inserted = [
        elif_indent + "elif self.api_key and not any(",
        inner + 'k.lower() == "x-api-key" and v',
        inner + 'or (k.lower() == "authorization" and v',
        inner + '    and not v.lower().startswith("basic "))',
        inner + "for k, v in headers.items()):",
        body_indent + MARKER,
        body_indent + 'headers["Authorization"] = "Bearer " + self.api_key',
        "",
    ]
    out = lines[: assign + 1] + [l + "\n" for l in inserted] + lines[assign + 1:]
    return "".join(out)


def main(argv):
    if len(argv) != 2:
        sys.stderr.write("usage: patch-ui-key.py <path/to/ui/server.py>\n")
        return 2

    path = pathlib.Path(argv[1])
    if not path.is_file():
        sys.stderr.write("patch-ui-key: no such file: %s\n" % path)
        return 2

    src = path.read_text(encoding="utf-8")

    if MARKER in src:
        print("ui proxy: already patched (%s)" % path)
        return 0

    patched = by_anchor(src)
    how = "anchor"
    if patched is None:
        patched = by_line_scan(src)
        how = "line scan"
    if patched is None:
        sys.stderr.write(
            "patch-ui-key: could not find the proxy's gateway branch in %s.\n"
            "Upstream most likely refactored Handler._proxy. Open the file, find the\n"
            "`if is_gateway:` block, and add this after `if auth: headers[...] = auth`:\n"
            "    elif self.api_key and not any(k.lower() in ('authorization', 'x-api-key') for k in headers):\n"
            "        headers['Authorization'] = 'Bearer ' + self.api_key\n" % path
        )
        return 3

    # Sanity: the result must still be valid Python, or the container dies at boot.
    try:
        compile(patched, str(path), "exec")
    except SyntaxError as e:
        sys.stderr.write("patch-ui-key: patch would not compile (%s) - refusing\n" % e)
        return 4

    path.write_text(patched, encoding="utf-8")
    print("ui proxy: patched via %s (%s)" % (how, path))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
