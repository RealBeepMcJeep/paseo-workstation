# paseo-workstation

A container image for a homelab [Paseo](https://github.com/getpaseo/paseo)
workstation: the Paseo daemon driving **Claude Code**, **Codex** and **Pi**
against shared projects. It also bundles **bladebro**, headless **Chromium**,
dev toolchains and language servers.

The image is published to `ghcr.io/realbeepmcjeep/paseo-workstation`.
Updating is meant to be just a redeploy (Komodo **Deploy**, or Dockge **Update**).

## What's inside

| Area | Contents |
|---|---|
| Base | `node:22-trixie-slim` (Debian 13, Node 22, the Node major Paseo's own image uses). Runs as UID/GID 568 |
| Agents | Paseo daemon (npm), Claude Code, Codex, Pi, bladebro |
| Browser | Debian Chromium, Xvfb (for bladebro's headful stealth mode). All tools share this one browser |
| Rust | stable, rustfmt, clippy, rust-analyzer, rust-src, `wasm32-unknown-unknown` |
| .NET | SDK 8, the current LTS SDK and the newest supported SDK (the default without a `global.json`); csharp-ls; ilspycmd. SDK-style net48/net472/net40 targets build via reference-assembly packages |
| Python | Debian Python 3.13, uv/uvx, ruff, pyright |
| TS/JS | Node 22, typescript-language-server, TypeScript 6 |
| Language servers for Claude | pyright, csharp-ls, rust-analyzer, typescript-language-server, marksman (Markdown), yaml-language-server (with Compose and GitHub Actions schemas). Loaded from image-owned plugins in `/opt/claude-plugins` |
| CLI tools | git, gh, tea (Gitea), jq, yq, ripgrep, fd, sqlite3, tree, shellcheck, ffmpeg, pdftotext, tmux, build-essential, cmake |
| Relay (optional, off by default) | A small Caddy that lets a proxy on another box ([hq-caddy](https://github.com/RealBeepMcJeep/hq-caddy)) reach loopback-only services and static folders in this container. See below |

Exact versions of the running image are in `/etc/paseo-workstation/versions.txt`.

## How updates work

```
every 6 h ─► probe upstream versions ─► same as :latest? ─► stop (≈1 min)
                                              │ no
                                              ▼
            build ─► build checks ─► run container + self-test ─► push :latest,
                                                                  :YYYYMMDD-HHMMSS, :sha-…
```

- `scripts/probe-versions.sh` resolves every input to an exact version: the base
  image digest, npm packages, GitHub/NuGet releases, Rust stable, .NET SDKs, and
  the ISO week. The ISO week makes Debian security updates land at least weekly.
- The hash of that output, plus every tracked build input (`Dockerfile`, `rootfs/`,
  `.dockerignore`, the probe script and the workflow), is stored as a label
  on the image. A scheduled run that computes the same hash builds nothing.
- A failed build or self-test publishes nothing, so `:latest` is always a build
  that passed.
- In-app updaters are disabled (Claude, Pi, bladebro, Codex update check). The
  image is the only update path.
- The workflow summary shows a diff of what changed since the published image.

## Repository flow

Source of truth: Gitea `AI-Goes-Fast/paseo-workstation`. A one-way Gitea **push
mirror** sends it to GitHub, where Actions builds the image. Nothing writes back
to the GitHub repo: the mirror would overwrite it. The workflow keeps its own
schedule alive through the API.

## One-time setup

1. Gitea → repo Settings → Mirror settings: add a push mirror to
   `https://github.com/RealBeepMcJeep/paseo-workstation.git` with "sync when
   commits are pushed" enabled. The GitHub repository must exist first.
2. After the first successful run: GitHub → Packages → `paseo-workstation` →
   Package settings → change visibility to **Public** so the host can pull
   without credentials.
3. Optional: in MCPHub create a `paseo` group and key, and add it to the
   stack's `.env` as `MCPHUB_KEY`.

## Deploying

Use [`compose.yaml`](compose.yaml) as the stack file (it is the deployed Komodo
stack; any Compose manager works). It bind-mounts the home and workspace
datasets, plus `/scratch` (disposable) and `/bulk` (large files), and gives the
container its own LAN IP on a macvlan network. Paseo's identity, relay pairing,
agent logins and history live in the home dataset.

Before moving or switching the stack, snapshot the home dataset. Recreating the
container ends running agent sessions; their history is kept.

What startup manages (in `rootfs/usr/local/bin/workstation-start` and
`workstation-config`). Everything else in the home is left alone:

- Git identity, plus a Gitea credential helper that reads `GITEA_TOKEN` from
  the environment and stores nothing.
- A `tea` login refreshed from `GITEA_TOKEN` on each start. It is stored in a
  0600 file, because tea cannot log in from the environment. tea checks the
  token against Gitea, so if Gitea isn't reachable yet at start, the login is
  retried in the background for about 10 minutes.
- MCP entries `mcphub` (Claude, Codex, Pi; only when `MCPHUB_KEY` is set) and
  `bladebro` (Claude, Codex). Configs reference `${MCPHUB_TOKEN}`, never the
  key. Pi keeps its own bladebro extension.
- Codex defaults `sandbox_mode = "danger-full-access"` and
  `approval_policy = "never"`. The container is the sandbox. In Paseo, pick
  **Full Access** for Codex sessions, because Paseo's own modes override these
  defaults.

Startup problems never stop the container. Check
`~/.paseo/workstation-startup-warnings.txt` and `~/.paseo/workstation-status.json`.

## Lifecycle and hooks

`tini` runs `workstation-start` (setup), which hands over to
`workstation-supervise`. That process runs Paseo, the optional relay and the
optional hooks, and on Stop/Update shuts them down in order:

1. `~/.config/workstation/shutdown` (if present and executable) runs first, with up
   to 75 seconds, for example to stop project services cleanly.
2. The relay stops gracefully.
3. Paseo stops gracefully.

`~/.config/workstation/autostart` (if present and executable) runs once in the
background after Paseo answers its health check, for example to start project
services after an Update. Both hooks log to `~/.paseo/autostart.log`, rotated at
1 MiB. Neither can block Paseo from starting. Compose allows 120 seconds for the
whole stop.

## Optional relay for a proxy elsewhere

Subdomains (`https://<name>.example.com`) are served by a proxy on its own box,
[hq-caddy](https://github.com/RealBeepMcJeep/hq-caddy), which takes its sites from a
Git repository. So restarting this container takes down only the sites it hosts. For
services here that listen only on `127.0.0.1`, that proxy goes through this relay:

| Setting | Effect |
|---|---|
| `PROXY_RELAY_PORT=8800` | Plain HTTP on this port. A numeric `X-Hq-Relay-Port` header (hq-caddy `relay`) forwards to `127.0.0.1:<port>`; `X-Hq-Relay-Root` (hq-caddy `relay_root`) serves that folder, if it is under `/workspace` with no hidden path parts; otherwise (hq-caddy `relay_files`) `www/<name>/` by the first label of the requested name. Off while unset |
| `PROXY_RELAY_TRUST=192.0.2.10` | The proxy's address(es), comma- or space-separated. Everyone else gets 403 (everyone, while unset). Their `X-Forwarded-*` headers are kept, so apps that trust loopback still see `https` |
| `PROXY_BIND=192.0.2.10` | Listen only on these addresses (comma- or space-separated). Default: all |
| `PROXY_CONFIG_DIR` | Folder holding `www/` (default `/workspace/proxy`) |

`www/<name>/` folders (or symlinks to build output under `/workspace`) are picked up
within a minute; dotfiles are never served. `workstation-proxy status` and
`workstation-proxy sites` show what the relay serves and skips. Set `PASEO_HOSTNAMES`
(e.g. `paseo.example.com`) so Paseo accepts its UI through the proxy.

Earlier images ran the whole proxy here (`PROXY_DOMAIN`, `PROXY_LAN_DOMAIN`, Cloudflare
DNS, TCP forwards, a sites page). Those settings are now ignored with a warning.

## Taking over a bladebro browser (`workstation-view`)

When an agent's browser needs a person (a login, a captcha), run `workstation-view`
in the container. It shows that browser in your own web browser through noVNC:

```sh
workstation-view list        # open bladebro browsers and their pages
workstation-view             # show the only one (or name it: workstation-view :99)
workstation-view new         # open a browser first, e.g. to log in for the agents
```

It prints a link and a fresh 8-character password, and stops after 30 minutes
(`WORKSTATION_VIEW_MINUTES`), a few seconds after that browser closes (even though
bladebro may keep its empty screen), or on Ctrl-C. Closing the viewer never closes
the browser. Everything listens on `127.0.0.1` only: x11vnc on the
browser's virtual screen, and a private Caddy on `WORKSTATION_VIEW_PORT` (default 6080)
that serves noVNC and passes `/websockify` to x11vnc. To use it from another machine,
publish that port through your proxy (hq-caddy: `import relay <name> 6080`) and set
`WORKSTATION_VIEW_URL` to that address, so the printed link is right.

bladebro closes an idle browser after `BLADE_IDLE_TIMEOUT` (the image sets 1800 s), so
there's time to take over. A login made in an agent's own browser stays in that
browser; to share it with other agents, the agent saves it (`state save <name>`).

## Checking a deployment

```sh
docker exec paseo workstation-selftest
```

This checks Paseo health, Chromium, the bladebro MCP handshake, Rust native and
WASM builds, net8.0 and SDK-style net48 builds with an ilspycmd round trip,
pyright/ruff, tsc and shellcheck, and reports memory use. When the relay is
enabled it also checks that it runs and answers. It uses a scratch directory and
needs no credentials.

## Rollback

Set `PASEO_IMAGE_TAG` in the stack's `.env` to an earlier **dated** tag
(`YYYYMMDD-HHMMSS`) and click Update. Each dated tag is one specific build, and
the workflow summary records its digest. Don't roll back with `sha-<commit>` tags:
they name the source commit, and scheduled rebuilds of the same commit with newer
upstream tools reuse them. If a newer agent version migrated its data, also
restore the home dataset snapshot while the stack is stopped.

## Secrets

The repository and image are public and contain no credentials. Tokens come
only from the stack's environment (`.env`) at runtime: `PASEO_PASSWORD`, `GITEA_TOKEN`,
`GH_TOKEN` and `MCPHUB_KEY`. Agent logins live in the home dataset.

## Changing the image

- New CLI tool from apt: add it to the first `RUN` in the `Dockerfile` and a
  `version` line in `workstation-check`.
- New upstream binary or npm package: add an `ARG`, install it with that exact
  version, and add an `emit` line to `scripts/probe-versions.sh`, so the probe
  notices new releases.
- Everything is installed as root but runs as user 568: end each install with
  `chmod -R a+rX` on its directory if the installer may leave files without
  read/execute for others. `workstation-check` fails the build, naming the file,
  if any executable in the tool directories can't run as 568.
- New Claude language server: add a plugin directory under
  `rootfs/opt/claude-plugins/` and append it to `CLAUDE_CODE_PLUGIN_DIRS`.

Local build: `docker build $(scripts/probe-versions.sh | sed 's/^/--build-arg /') -t paseo-workstation .`
