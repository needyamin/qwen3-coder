# Ternary-Bonsai-2-9B on CPU — Docker, LAN API, chat UI

Deploys [colibri](https://github.com/JustVugg/colibri) with the `bonsai-9b`
catalog model on a CPU-only Ubuntu server, behind an OpenAI-compatible API that
any machine on your network (and any browser origin) can call, and a chat UI
behind a login.

```
./install.sh
```

That is the whole install. It checks the machine, clones the engine, builds the
image, removes any other model snapshot, downloads ~2.6 GB, writes `.env`,
starts the containers, waits for the model to load, and runs a smoke test. It
prints the generated API key and UI password at the end.

## Why this model and not Qwen3-Coder

`qwen3-coder-q3` is **13.8 GB** and needs ~17 GB of disk once the image and OS
are counted. On a 14 GB budget it cannot be installed — the download dies around
86%. `bonsai-9b` is **2.6 GB** and lands at ~7 GB total, so the box keeps half
its disk and the model answers at ~22 tok/s instead of ~7.

| Model | Disk | RAM (min/run) | Fits 14 GB? | Notes |
|---|---|---|---|---|
| `bonsai-4b` | 1.2 GB | 3 / 4 GB | Comfortably | Smallest, fastest |
| **`bonsai-9b`** | **2.6 GB** | **4 / 6 GB** | **Comfortably, ~7 GB total** | **Default** |
| `bonsai-27b` | 7.9 GB | 10 / 12 GB | Yes, ~1.7 GB spare | Better answers, ~7 tok/s |
| `inkling2-mini-iq2` | 9 GB | 4 / 12 GB | Tight (~0.6 GB) | MoE, vision, tools |
| `qwen38-27b-iq2` | 9 GB | 10 / 12 GB | Tight | Dense, thinking |
| `qwen3-coder-q3` | 13.8 GB | 7 / 15 GB | **No** | Needs ~20 GB free |

Switch with one flag — the previous snapshot is deleted on the way in, so the
two never have to fit side by side:

```bash
./install.sh --catalog bonsai-27b --label ternary-bonsai-2.5-27b
./install.sh --catalog inkling2-mini-iq2 --label inkling-2-mini
```

> The repository name still says `qwen3-coder` from the original target. The
> bundle is model-agnostic — `--catalog` and `--label` are the only things that
> change.

## Switching models

`./install.sh --catalog <id>` does the whole swap. What it removes, in order,
before the download:

1. **The running container**, because the engine holds the old shards open.
2. **Every other snapshot in `models/`** — with each path and size printed
   first. Only directories that carry a colibri marker (`config.json`,
   `.colibri`, `model_index.json`, `gguf.json`) are touched, and only at depth 1
   or 2, so a copy left one level down (`models/hf/<id>`) goes too. Loose
   `.gguf`/`.safetensors` files sitting directly in `models/` belong to no
   snapshot and are removed as well. A path that resolves outside `models/`
   (a symlink) is skipped with a warning, and nothing inside the snapshot being
   installed is ever touched. The snapshot being installed is never deleted.
3. **The contents of `state/`** — `setup.json` says which model was chosen,
   `install-state.json` holds resume markers, and the tuner profile was measured
   on the old model. Left in place, the first one alone makes `coli setup` think
   the job is done. The directory itself stays, because the container's uid 1000
   must keep owning it.

Then it downloads, and `.env` is rewritten with the new `MODEL_SUBDIR` and
`MODEL_ID`, which is what makes compose recreate the container.

Two ways to opt out:

```bash
./install.sh --keep-models    # delete nothing, keep every snapshot
./install.sh --skip-download  # models/ is yours; prune is skipped entirely
```

`--check` never deletes anything — it prints the machine report and exits before
this step. The size guard also got stricter: a snapshot now has to be at least
85% of the catalog's documented size, so a download that stopped halfway is
re-downloaded instead of served.

At the end of the run the installer **verifies** the result instead of assuming
it: it walks `models/` to depth 3 for weight files outside the model in use,
prints what the directory actually contains, and checks `~/colibri-models` and
`~/.cache/huggingface/hub` for a second copy — reporting those with the command
to remove them, never deleting them, because they are outside `models/` and a
wrong guess there costs more than the disk it saves. "The prune ran" and "the old
model is gone" are different claims; this is the second one.


## Files

| File | Purpose |
|---|---|
| `install.sh` | The installer. Idempotent, resumable, `--check` for a dry report. |
| `Dockerfile` | Two-stage build. Portable `x86-64-v3` ISA, non-root, healthcheck. |
| `entrypoint.sh` | Builds the CLI from env vars. Omits `--api-key`/`--cors-origin` when unset. |
| `docker-compose.yml` | Ports, mounts, limits, restart policy, hardening. |
| `scripts/patch-ui-key.py` | Runs in the image build: makes the UI's `/v1` proxy authenticate a browser that is not on this box (see trap 7). Fails the build loudly if upstream refactors the anchor. |
| `caddy/Caddyfile.in` | Template for the login proxy in front of the chat UI. Rendered by `install.sh`, validated before it is used. |
| `caddy/test-render.sh` | Harness for the renderer: generated login, reuse from `.env`, hostile passwords, `--no-ui-auth`, `serve-only`. Deploys nothing. |
| `scripts/test-prune.sh` | Harness for the model swap: builds a throwaway `models/` and asserts the old snapshot goes, the target stays, an unmarked folder survives, and a symlink cannot reach outside. |
| `scripts/test-ui-key-patch.sh` | Harness for the `/v1` proxy patch: a stand-in gateway that requires a bearer token, then five credential cases — `Basic` replaced, no credential, correct `Bearer`, wrong `Bearer`, `x-api-key`. |
| `.env.example` | Every knob, annotated. `install.sh` generates the real `.env`. |

## What a fresh box needs

Only one thing: **root**, if Docker isn't already there.

The installer provisions Docker itself — it adds Docker's official apt
repository with its signed key and installs `docker-ce`, the CLI, containerd,
buildx, the compose plugin and `git`. It uses `download.docker.com` rather than
`get.docker.com`, which Docker explicitly does not recommend for servers.

That is the **only** step that modifies the host. Everything else — the engine
build, the model download, the runtime — happens in Docker. `python3`, `gcc`,
`curl` and `openssl` are *not* required on the host.

```bash
sudo ./install.sh                       # installs Docker if missing
./install.sh --no-install-docker        # fail instead, if you manage Docker yourself
```

## Why the script looks the way it does

Five things will bite you if you hand-roll this, and each is handled:

**1. Binding to `0.0.0.0` is refused by default.** The engine only trusts
loopback unless `COLI_ALLOW_INSECURE_BIND=1` is set. The image sets it.

**2. Docker's port mapping trips the DNS-rebinding guard.** The container sees
its own address, never the browser's, so a request to `http://<server-ip>:8000`
returns `403 Host header not allowed`. Fixed with `--allowed-host`.

**3. An empty `--api-key` is not "no auth".** It demands an *empty* bearer token
and rejects everything. `entrypoint.sh` adds the flag only when the variable is
non-empty.

**4. Host ports and container ports are not the same thing.** The container
always listens on 8000 (API) and 8790 (UI); compose maps the host ports onto
those. If the listen port followed `API_PORT`, then `--api-port 8080` would make
the server listen on 8080 while Docker forwarded to 8000 — connection refused,
with no obvious cause.

**5. One engine binary per model family, and `COLI_ENGINE` must stay unset.**
colibri ships a separate C binary per family (`colibri` for GLM, `qwen36`,
`qwen38`, `inkling`, `olmoe`, …). In `c/coli`, `engine_for()` returns the GLM
binary for *every* family when `COLI_ENGINE` is set. Pinning it — which upstream's
GLM-only slim image does deliberately — makes a Ternary-Bonsai checkpoint run on
the GLM engine and die on `this engine requires n_group=1 (GLM-5.2)`, which reads
like a corrupt model rather than a wrong binary. This image builds five engines
and leaves `COLI_ENGINE` unset so resolution is per-model.

**6. Two more, subtler.** The image builds with `ARCH=x86-64-v3`, never
`-march=native` — a native build bakes in the builder's ISA and SIGILLs on a
different CPU. And the container runs as uid 1000, so `install.sh` hands it
ownership of `models/` and `state/`; Docker creates *named volumes* as root,
which uid 1000 cannot write, hence bind mounts.

**7. The chat UI authenticates the gateway server-side, and upstream only does
that for loopback.** `ui/server.py` proxies `/v1` to the gateway and injects the
bearer token from `COLI_API_KEY` — but only through `_session_auth_header()`,
which returns `None` unless the TCP peer is loopback **and** the `Host` header is
`127.0.0.1`/`localhost` **and** the request carries the UI's own session cookie.
A browser reaching the UI through Docker's port mapping arrives from the bridge
gateway (172.x); through a Cloudflare tunnel it arrives from `cloudflared`;
through a reverse proxy, from the proxy. Never loopback. The proxy then forwards
`/v1/models` with no credentials, the gateway answers `401`, the page sets
`online=false` and renders **"No model / engine not reachable"** — while
`curl -H "Authorization: Bearer $API_KEY" http://host:8000/v1/models` answers
perfectly, because that request carries the key itself. `scripts/patch-ui-key.py`
runs during the image build and injects the key for any request that brings none
of its own; the token stays in the container's environment and never reaches the
browser. `install.sh`'s smoke test now probes `:8790/v1/models` **without** a
token, which traverses the port mapping and therefore reproduces the failure.

The honest consequence: whoever can open the UI can use the model, so 8790 is a
full-access surface. Publish it through Cloudflare Access, or keep it on the LAN
and expose only 8000 with the key.

**7b. `Basic` is not a gateway credential.** Once the login proxy sits in front,
*every* request carries `Authorization: Basic …`, and the gateway compares the
Authorization header to `Bearer <key>` — so forwarding it verbatim is a 401 on
every API call from the page, which the UI reports as "engine not reachable"
(`Il motore non risponde`) while `/health` still answers, because `/health` is
served before the gateway's auth check. The patch therefore replaces a `Basic`
header instead of deferring to it; only a real `Bearer`/`x-api-key` is treated
as the caller's own. `scripts/test-ui-key-patch.sh` covers exactly this case —
run it after touching the patch.

**8. The UI port must not be published by the engine container.** Once the UI
proxies `/v1` with the key injected, the page is a full-access client — so a
`8790` published straight from the engine is a second door with no lock, and any
login put in front of the first one is theatre. That is why `docker-compose.yml`
now only `expose`s 8790 and a separate `ui` service (Caddy, in the `ui` profile)
owns the host port. If you add a port mapping back "just for testing", you have
removed the login.

## Options

```
./install.sh --check                  # machine report, creates nothing
./install.sh --no-install-docker      # never touch the host's packages
./install.sh --no-auth                # open API, no bearer token
./install.sh --api-key 'my-token'     # choose your own key
./install.sh --ui-password 's3cret'   # choose the chat UI login
./install.sh --ui-user me             # rename the chat UI account
./install.sh --no-ui-auth             # open chat UI, no login
./install.sh --serve-only             # no chat UI, API only
./install.sh --allowed-host 192.168.1.50,colibri.lan
./install.sh --cors-origin https://app.example.com
./install.sh --threads 4 --ram 12
./install.sh --models-dir /srv/models
./install.sh --catalog bonsai-27b --label ternary-bonsai-2.5-27b
./install.sh --catalog qwen3-coder-q3 --label my-coder
./install.sh --keep-models            # keep other snapshots on disk
./install.sh --api-port 8080 --ui-port 8791
./install.sh --skip-download          # model already on disk
./install.sh --update                 # git pull the engine, then rebuild
./install.sh --rebuild                # rebuild only
./install.sh --arch x86-64            # CPU predates AVX2
./install.sh --down                   # stop and remove, keep model
```

## Endpoints

```
http://<server-ip>:8000/v1      OpenAI-compatible API      bearer token
http://<server-ip>:8000/health  liveness + max_tokens
http://<server-ip>:8790         chat UI (web mode)         login (admin / see .env)
```

```bash
export COLI_KEY=<printed by install.sh>
curl http://<server-ip>:8000/v1/chat/completions \
  -H "Authorization: Bearer $COLI_KEY" \
  -H 'Content-Type: application/json' \
  -d '{"model":"ternary-bonsai-2-9b","messages":[{"role":"user","content":"hi"}]}'
```

The chat UI asks for the login above in a browser dialog. From a script, the
same thing is `curl -u admin:<password> http://<server-ip>:8790/`.

## Performance on a 16 GB / 6th-gen i7

Honest numbers for the default, `bonsai-9b`:

- The model wants **6 GB resident** and the box has ~12 GB usable, so it never
  streams from disk and the page cache has room to breathe.
- Upstream measures **21.6–23.3 tok/s on a CPU** for this one. That is fast
  enough that the reply appears as it is written, not in one lump.
- It is a 9B in ternary weights, so it is **noticeably weaker than the 27B** on
  anything that needs reasoning. If answer quality matters more than speed:
  `--catalog bonsai-27b --label ternary-bonsai-2.5-27b` gives ~3–4 tok/s on the
  same 4 cores — every parameter is read for every token, so it is
  bandwidth-bound and slow, but it is a much better model.
- `THREADS` must be **physical** cores (4 on an i7-6700), not `nproc`.
  Oversubscribing hyperthreads makes decode *slower*. The installer derives
  physical cores by de-duplicating `lscpu`'s per-thread rows.
- `MAX_QUEUE=1` is deliberate. With 4 cores, two concurrent generations are
  slower than two sequential ones.

Disk budget for the default: **2.6 GB model + 0.89 image + ~2 CT OS + ~1.5
build cache ≈ 7 GB.** The installer requires 8 GB free by default; override with
`--min-disk N` if you have measured your own headroom. Switching models does not
need both to fit — the old snapshot is removed first.

## Login for the chat UI

The chat UI has **no authentication of its own** — upstream assumes you run it on
`127.0.0.1` and open it yourself. Behind a tunnel that assumption is gone: anyone
who finds the hostname can chat, and chatting is this CPU. The API key does not
help here, because the UI proxies `/v1` with the key injected server-side
(see trap 7) — the page *is* a full-access client.

So the UI is no longer published. A Caddy sidecar (`colibri-ui-auth`) owns the
host port, asks for a password, and only then proxies to `8790`:

```
browser ──▶ :8790 (Caddy, basic auth) ──▶ colibri:8790 (UI) ──▶ :8000 (gateway)
```

```bash
./install.sh                          # generates a login, prints it at the end
./install.sh --ui-password 's3cret'   # choose your own
./install.sh --ui-user me             # rename the account (default: admin)
./install.sh --no-ui-auth             # leave the UI open (not recommended)
```

`install.sh` reuses the password from `.env` on re-run, so re-installing never
locks you out. To rotate it, edit `UI_PASSWORD` in `.env` and re-run: the bcrypt
hash in `caddy/Caddyfile` is regenerated from it, and the proxy is restarted so
it actually loads it. Only the hash is written to that file — the password
itself lives in `.env` (mode 600) and in your head.

> **Why the restart is explicit.** Caddy reads its configuration once, at start,
> and `admin off` means nothing tells it to reload. Compose does not recreate a
> container because a bind-mounted file changed either — so a rotated password
> would sit in `caddy/Caddyfile` while the running proxy kept the old hash, and
> every login would 401 with the password the installer just printed. The
> installer restarts the proxy after rendering, and mounts the `caddy/`
> **directory** rather than the single file, because a single-file bind mount
> pins the inode Docker resolved at start and `mv` creates a new one.

**Two things worth knowing:**

- **Leave the UI's Settings → Connection → key field empty.** The browser sends
  its basic-auth credential as `Authorization: Basic …`; if the page also sets
  `Authorization: Bearer …` it *replaces* it, and every request 401s. You never
  need that field — the proxy injects the key server-side.
- **Basic auth is only as private as the transport.** It is plaintext inside the
  header. Behind the Cloudflare tunnel that is TLS, so fine; over plain HTTP on a
  shared network it is not.

If you already front this with **Cloudflare Access** (Zero Trust → Access →
Applications → your hostname, policy = "emails ending in @yourdomain"), keep it
on. Access blocks at the edge, so a bot sweep costs you nothing at all — not even
a TCP handshake — and it supports real identity (Google, GitHub, one-time PIN)
instead of one shared password. The Caddy login is the fallback for when there is
no such proxy in front.

## Security

The defaults are **auth on, CORS open** — a key is generated unless you pass
`--no-auth`, and a UI login unless you pass `--no-ui-auth`.

**The threat model that matters is your browser, not your neighbours.** Any web
page that a browser on your LAN loads can send a `POST` to `http://<server>:8000`
— CORS never blocks the *request*, only the *response read*. So with no auth,
visiting the wrong page silently burns your CPU. That is why a key is on by
default; it costs you one exported variable and closes the hole.

`CORS_ORIGIN=*` is set because you asked for unrestricted cross-origin access.
It means any origin may *read* responses. Combined with `--no-auth` that is an
open relay on your LAN.

`ALLOWED_HOST` empty disables the DNS-rebinding guard (`--allowed-host '*'`).
Worth knowing: while CORS is `*` the guard is redundant, but the moment you
tighten `CORS_ORIGIN` to one origin, a rebind attack (`evil.com → your IP`)
becomes *same-origin* in the browser, so **no CORS check happens at all** and
your restriction is bypassed. Set it to your LAN IP to close that for free:

```bash
./install.sh --allowed-host 192.168.1.50,colibri.lan
```

The real backstop is a firewall — it is the only thing that actually implements
"restricted interface":

```bash
sudo ufw default deny incoming
sudo ufw allow from 192.168.1.0/24 to any port 8000 proto tcp
sudo ufw allow from 192.168.1.0/24 to any port 8790 proto tcp
sudo ufw enable
```

**Do not port-forward this to the internet.** It has no TLS, no rate limiting,
and the engine parses untrusted model files with a C parser. The engine's own
refusal to bind non-loopback without an explicit opt-in is telling you the same
thing. If you need it outside the LAN, put a tunnel in front — and then put
Access in front of the tunnel, because a public hostname is swept by bots within
hours and every one of those requests is answered by this CPU unless something
upstream says no.

The chat UI port is a full-access door even with the API key set, which is why it
is behind the login proxy and not published directly. See
[Login for the chat UI](#login-for-the-chat-ui).

The container runs as uid 1000 with `cap_drop: ALL`, `no-new-privileges` and
`pids_limit`. `mem_limit` is deliberately *not* set: the model legitimately needs
~15 of 16 GB, so a cap would OOM it during load instead of degrading gracefully.

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `403 Host header not allowed` | DNS-rebinding guard | `--allowed-host <your-ip>` |
| `401 Unauthorized` | API key required | send `Authorization: Bearer <key>`, or `--no-auth` |
| `SIGILL` / illegal instruction | CPU lacks AVX2 | `./install.sh --arch x86-64 --rebuild` |
| Container restarting in a loop | model unreadable by uid 1000 | `sudo chown -R 1000:1000 models state` |
| `MODEL_SUBDIR missing` | `.env` absent or model incomplete | run `./install.sh` |
| **old model still served after a switch** | container not recreated, or the snapshot was never replaced | `./install.sh` recreates on a `.env` change; check `grep MODEL_SUBDIR .env` and `ls models/` |
| **`models/` still holds the old snapshot** | `--keep-models` or `--skip-download` was used | run `./install.sh` with neither |
| Old model still there after a full run | the copy is outside `models/` (colibri's default root, an HF cache), which the installer reports but never deletes | read the `another copy outside` warning and `sudo rm -rf` that path |
| Download restarts from zero every run | the snapshot is under 85% of the catalog size, so it counts as interrupted | let it finish, or `--skip-download` once you have verified it by hand |
| API up, UI dead | `web` mode needs 8790 | check `--ui-port`, or use `--serve-only` |
| **UI unreachable, nothing on 8790** | the login proxy did not start | `docker compose --profile ui ps`; the engine no longer publishes 8790 itself |
| **UI answers with no login prompt** | `--no-ui-auth`, or the proxy is bypassed | `grep -c basic_auth caddy/Caddyfile` should be 1; then `./install.sh` |
| Login dialog loops / 401 after typing the password | the proxy is running a hash that does not match `.env` — Caddy reads its config once at start, and compose does not recreate a container because a bind-mounted file changed | `docker restart colibri-ui-auth`, then `./install.sh` to confirm. Fixed for new installs in 1.4.1. |
| Login works, then chat requests 401 | the UI's Settings key field is set, and its `Bearer` replaces the browser's `Basic` | clear that field; the proxy injects the key server-side |
| `caddy: config is not valid` on install | the Caddyfile did not render | the installer prints Caddy's own error; check `caddy/Caddyfile.in` was not edited |
| **UI loads but lists no model** | the UI proxy reaches the gateway without a credential, gets `401`, and marks itself offline | fixed in the image by `scripts/patch-ui-key.py`; if you are on an older image: `./install.sh --rebuild` |
| **`Il motore non risponde` / "engine not reachable" behind the login** | the `Basic` header from the login proxy was forwarded to the gateway, which only accepts `Bearer <key>` | fixed in 1.4.2 (`Basic` is now replaced); `git pull && ./install.sh` |
| Completion returns empty `content` | reasoning model spent the token budget on `reasoning_content` | raise `max_tokens`, or disable thinking |
| UI works locally, breaks via tunnel | UI served over HTTPS but pointed at `http://127.0.0.1:8000` | leave the UI's base URL at same-origin; tunnel port **8790** only |
| Tunnel loads the page, everything else 403 | Cloudflare passes a Host name the UI does not know | not an issue here: the container binds `0.0.0.0`, so the UI's own host guard is off; the *gateway's* guard is what `ALLOWED_HOST` controls |
| Very slow tokens | SATA/HDD, or RAM exhausted | move model to NVMe, lower `COLI_RAM` |
| `port is already allocated` | 8000 or 8790 taken | `--api-port` / `--ui-port` |
| Model mount looks empty (Windows) | Git Bash passes `/c/...`, which Docker Desktop mounts as an empty dir | handled automatically via `cygpath`; or pass `--models-dir "C:/path/to/models"` |

Verified build: image is **886 MB**, compiles in ~20 s, links `libgomp`, and the
binary carries ~4000 AVX2/FMA instructions — confirming the `x86-64-v3` target
actually landed rather than silently falling back to scalar code.

```bash
docker compose logs -f
docker stats colibri-qwen3-coder
./install.sh --check
```
