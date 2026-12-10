# kdeyoga corpusminder as the off-LAN swarm desk

Goal: review and answer swarm items from outside the LAN (a coffee shop, a waiting
room) through kdeyoga's corpusminder, `https://corpusminder.oconeco.com`, which sits
behind Cloudflare Access (email invite). Tracked in issue #1169.

## Decisions (Sean, 2026-12-09)

- corpusminder (the web app) **never runs restarts or deploys**. It only carries
  Sean's answers.
- minti9 swarm coordinators redeploy **their own app only**, with
  `/opt/work/sysadmin/deploy-app.sh` (health check and automatic rollback built in).
- minti9 dev redeploys need no approval. **kdeyoga redeploys need Sean's approval**,
  given as an operator answer in the forum.
- kdeyoga deploys must refuse unless minti9 dev is healthy on the same commit:
  seanoc5/sysadmin#63.
- Workers (Docker) never get deploy rights.

## Why this works without new plumbing

- All runner ↔ corpusminder traffic leaves minti9: events are POSTed, answers and wake
  decisions are polled (see [cminder-bridge.md](cminder-bridge.md)). kdeyoga never
  needs to reach into minti9, so switching a swarm is a settings change.
- Swarms reach kdeyoga over the LAN (`http://kdeyoga:8081`); Cloudflare Access only
  guards the browser side.
- Only a forum Admin/Owner answer without an API key counts as an instruction, so an
  approval from the phone is already trusted and nothing else is.
- Sudoers already allow `systemctl start|stop|restart` and the jar `install` for
  corpusminder, fand-app, samlytics and civicstrata on both hosts without a password,
  and minti9 can ssh to kdeyoga non-interactively (checked 2026-12-09).

## Switch one swarm to the kdeyoga desk

Example: the corpusminder-spring swarm (`/opt/work/springboot/corpusminder-spring`).

1. In kdeyoga corpusminder (browser): find or create the swarm's forum; note its
   **forum id** and **workspace id**; create an **API key that can write** for the
   account the swarm posts as. The agent key `CM_KDEYOGA_API_KEY` is read-only and
   will not work.
2. **Settle the swarm's open Needs-you items on the old desk first.** Their `cm_id`
   values are ids on the old instance; after the switch `needs-you.sh done` would send
   that id to kdeyoga and could complete an unrelated kdeyoga item. List them with:
   ```
   jq -c 'select(.done==null or .done==false)|{label,cm_id,title}' .swarm/needs-you.jsonl
   ```
3. Point the swarm at kdeyoga. `.swarm/.env` is git-excluded, and it outranks the
   host `.env` (`CMINDER_URL=http://localhost:8085`), so other swarms are untouched:
   ```
   cd /opt/work/springboot/corpusminder-spring/.swarm
   sed -i 's/^CMINDER_FORUM_ID=.*/CMINDER_FORUM_ID=<kdeyoga forum id>/' .env
   cat >> .env <<'EOF'
   CMINDER_URL=http://kdeyoga:8081
   CMINDER_API_KEY=<kdeyoga key>
   CMINDER_WORKSPACE_ID=<kdeyoga workspace id>
   EOF
   ```
4. Restart only the watcher (coordinator and workers keep running). Each swarm runs
   on its own tmux server, `swarm-<project folder name>`; find the watcher pane, then
   respawn it:
   ```
   tmux -L swarm-corpusminder-spring list-panes -a -F '#{pane_id} #{pane_start_command}' | grep coordinator-watch
   tmux -L swarm-corpusminder-spring respawn-pane -k -t <pane id>
   ```
5. Verify: new events appear in the kdeyoga forum within about 30 seconds,
   `.swarm/cminder-events.log` shows no new errors, and a test answer posted from the
   phone reaches the coordinator's inbox.

Not carried over: events already sent to the old desk. The kdeyoga forum starts at the
switch.

**Undo:** remove the three added lines, put the old `CMINDER_FORUM_ID` back, and
respawn the watcher pane again.

## Still to build (#1169)

- Coordinator skill: own-app redeploy on minti9; for kdeyoga, file a "restart
  suggested" Needs-you item and run `deploy-app.sh k <app>` only after approval.
- Per-swarm own-app setting in `.swarm/.env` (e.g. `SWARM_DEPLOY_APP=fand-app`).
- Decide whether a switched swarm's items stop going to minti9's personal
  corpusminder (:8085) entirely (recommended: one desk per swarm).
