# `swarmd` Phase 1 Pilot Runbook (`publicdocs-harvest-py` → `SAMlytics`)

Implements [ADR 0010](./adr/0010-swarmd-go-control-plane-and-open-desk.md). All other Bash swarms stay untouched during the pilot.

## 1. One-Time GitHub App Setup (~5 minutes)

Create one personal GitHub App (`sean-swarm-runner`) under GitHub **Settings → Developer settings → GitHub Apps**:

- **Repository permissions:**
  - `Contents`: Read & Write
  - `Pull Requests`: Read & Write
  - `Issues`: Read & Write
  - `Checks`: Read
  - `Metadata`: Read
- **Explicitly OFF (permanently, ADR 0010 / C6):** `Workflows`, `Administration`, org-level permissions.
- **Install on:** `seanoc5/publicdocs-harvest-py` first (add `SAMlytics` when promoting Pilot #2).
- **Save private key:**
  ```bash
  mkdir -p ~/.config/swarm && chmod 700 ~/.config/swarm
  # save downloaded .pem as ~/.config/swarm/github-app.pem
  chmod 600 ~/.config/swarm/github-app.pem
  ```

## 2. Build & Validate Configs

```bash
go build -o ~/.local/bin/swarmd ./cmd/swarmd
go build -o ~/.local/bin/swarm  ./cmd/swarm

# Copy example host.yml, fill in app_id & installation_id, then validate:
swarmd --config ~/.config/swarm/host.yml --check-config
```

## 3. Pilot #1 — `publicdocs-harvest-py` (`no-dood`)

1. Commit `deploy/examples/publicdocs-harvest-py.config.yml` as `<repo>/.swarm/config.yml`.
2. Stop only the legacy watcher for `publicdocs-harvest-py` (`scripts/llm-stop.sh` in that repo).
3. Seed 3–5 small `night-ok` housekeeping issues for fast end-to-end signal.
4. Start `swarmd` (foreground or systemd user unit):
   ```bash
   swarmd --config ~/.config/swarm/host.yml --ui-addr 127.0.0.1:7777
   ```
5. Observe and operate locally:
   - `swarm status`
   - `swarm tail publicdocs-harvest-py#<issue> --follow`
   - `swarm shell publicdocs-harvest-py#<issue>` / `swarm resume publicdocs-harvest-py#<issue>`
   - `swarm decide <decision-id> merge`
   - Or open `http://127.0.0.1:7777` for the built-in local reference desk.

## 4. Pilot #2 — `SAMlytics` (`standard`, Testcontainers)

Once 2–3 Pilot #1 runs finish cleanly:
1. Add `SAMlytics` to the GitHub App installation.
2. Commit `deploy/examples/SAMlytics.config.yml` as `/opt/work/springboot/SAMlytics/.swarm/config.yml`.
3. Uncomment `SAMlytics` in `~/.config/swarm/host.yml`, stop its legacy watcher, and restart `swarmd`.

## 5. Instant Rollback (2 commands, zero data loss)

```bash
systemctl --user stop swarmd   # or Ctrl-C if running in foreground
cd /opt/work/oconeco/publicdocs-harvest-py && /opt/work/llm-swarm-runner/llm-start.sh
```

Full repo rollback anchor (if ever needed): git tag `pre-swarmd-rewrite` (`e1a0c92`), branch `legacy/tmux-bash`, Docker image `llm-swarm-runner:pre-swarmd`.

## Extra worker mounts and env (#1311)

A project in `host.yml` can give its workers read access to data outside the repo.
Paths and variable names live only in `host.yml`, never in the committed `.swarm/config.yml`.

```yaml
projects:
  - path: /opt/work/fand-etl
    extra_mounts:
      - path: /mnt/onedrive/john   # mounted at the same path in the container
        mode: ro                   # ro (default) or rw
    env_allow: [FAND_DB_URL]       # names only; values come from swarmd's own environment
```

`--check-config` fails if a mount path is missing, relative, or would expose the Docker
socket, a home credential folder (`~/.ssh`, `~/.aws`, `~/.claude`, ...), a system
directory, or swarmd's own files. A mount is refused when it is, is inside, or contains
any of these (so mounting `/`, `/var` or your whole home folder fails too), and a
symlink is judged by where it points:

- system directories: `/etc`, `/run`, `/var/run` (covers `/run/user/<uid>` with the rootless
  Docker socket and the ssh/gpg agent sockets), `/proc`, `/sys`, `/dev`, `/boot`, `/root`,
  `/var/lib/docker`, plus the folder in `$XDG_RUNTIME_DIR` when it is set;
- swarmd's own files, read from the loaded `host.yml`: the GitHub App private key
  (`github_app.private_key_path`), the state database (`state_db`, with its `-wal` and `-shm`
  files), the control socket (`socket_path`) and `host.yml` itself. Relocating any of them
  moves the protection with it. A data folder next to them is still fine.

Env values are passed
as `docker run -e NAME`, so they never appear in docker arguments or logs.

Also refused: a mount path containing `:` (it changes how docker reads `-v`), the credential
files `~/.claude.json`, `~/.pgpass` and `~/.config/rclone`, and any `env_allow` name that
could replace the worker's own credentials: `GH_TOKEN`, `GITHUB_TOKEN`, `PATH`, `HOME` and
anything starting `ANTHROPIC_`, `CLAUDE_`, `GIT_`, `DOCKER_`, `SSH_` or `LD_` (docker lets the
last `-e` win, so a forwarded name would override the scoped value). A name that is not set in
swarmd's environment only warns (`--check-config` and daemon start); docker drops it silently.
