# Qwen3-Coder-30B-A3B (Q3) on CPU — Docker, LAN API, chat UI

Deploys [colibri](https://github.com/JustVugg/colibri) with the `qwen3-coder-q3`
catalog model on a CPU-only Ubuntu server, behind an OpenAI-compatible API that
any machine on your network (and any browser origin) can call.

```
./install.sh
```

That is the whole install. It checks the machine, clones the engine, builds the
image, downloads ~14 GB, writes `.env`, starts the container, waits for the model
to load, and runs a smoke test. It prints the generated API key at the end.

## Files

| File | Purpose |
|---|---|
| `install.sh` | The installer. Idempotent, resumable, `--check` for a dry report. |
| `Dockerfile` | Two-stage build. Portable `x86-64-v3` ISA, non-root, healthcheck. |
| `entrypoint.sh` | Builds the CLI from env vars. Omits `--api-key`/`--cors-origin` when unset. |
| `docker-compose.yml` | Ports, mounts, limits, restart policy, hardening. |
| `.env.example` | Every knob, annotated. `install.sh` generates the real `.env`. |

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

**5. Two more, subtler.** The image builds with `ARCH=x86-64-v3`, never
`-march=native` — a native build bakes in the builder's ISA and SIGILLs on a
different CPU. And the container runs as uid 1000, so `install.sh` hands it
ownership of `models/` and `state/`; Docker creates *named volumes* as root,
which uid 1000 cannot write, hence bind mounts.

## Options

```
./install.sh --check                  # machine report, creates nothing
./install.sh --no-auth                # open API, no bearer token
./install.sh --api-key 'my-token'     # choose your own key
./install.sh --serve-only             # no chat UI, API only
./install.sh --allowed-host 192.168.1.50,colibri.lan
./install.sh --cors-origin https://app.example.com
./install.sh --threads 4 --ram 12
./install.sh --models-dir /srv/models
./install.sh --catalog qwen3-coder-q3 --label my-coder
./install.sh --api-port 8080 --ui-port 8791
./install.sh --skip-download          # model already on disk
./install.sh --update                 # git pull the engine, then rebuild
./install.sh --rebuild                # rebuild only
./install.sh --arch x86-64            # CPU predates AVX2
./install.sh --down                   # stop and remove, keep model
```

## Endpoints

```
http://<server-ip>:8000/v1      OpenAI-compatible API
http://<server-ip>:8000/health  liveness + max_tokens
http://<server-ip>:8790         chat UI (web mode)
```

```bash
export COLI_KEY=<printed by install.sh>
curl http://<server-ip>:8000/v1/chat/completions \
  -H "Authorization: Bearer $COLI_KEY" \
  -H 'Content-Type: application/json' \
  -d '{"model":"qwen3-coder-30b-a3b","messages":[{"role":"user","content":"hi"}]}'
```

## Performance on a 16 GB / 6th-gen i7

Honest numbers, because the model does not fully fit in RAM:

- The model wants **15 GB resident**; you have ~12 GB usable under Ubuntu.
- Expect **8–13 tok/s** if the model sits on NVMe and the expert set mostly fits.
  On SATA expect 4–6; on spinning rust, don't.
- `THREADS` must be **physical** cores (4 on an i7-6700), not `nproc`.
  Oversubscribing hyperthreads makes decode *slower*: it is memory-bandwidth-bound,
  so the 8 logical CPUs just contend. The installer derives physical cores by
  de-duplicating `lscpu`'s per-thread rows.
- If it swaps, **lower** `COLI_RAM` rather than raising it — a smaller resident
  set streams predictably, one that thrashes does not.
- `MAX_QUEUE=1` is deliberate. With 4 cores, two concurrent generations are
  slower than two sequential ones.

## Security

The defaults are **auth on, CORS open** — a key is generated unless you pass
`--no-auth`.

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
thing.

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
| API up, UI dead | `web` mode needs 8790 | check `--ui-port`, or use `--serve-only` |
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
