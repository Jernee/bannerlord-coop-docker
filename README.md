# Bannerlord Co-op dedicated server in Docker (Linux, Wine)

Runs the official [Bannerlord Co-op](https://github.com/Bannerlord-Coop-Team/BannerlordCoop) Windows
dedicated server on Linux under Wine.

**This repo contains no server files.** On first start the container downloads the server from the
Co-op team (the same file as <https://bannerlordcoop.com/download/server>), checks its size and
SHA-256 against the release's `manifest.json`, and unpacks it into `./data`. The image is just
Debian + Wine + three scripts.

## Requirements

- Docker Engine 24+ with Docker Compose v2
- ~3 GB for the image, ~8 GB in `./data`
- UDP ports 4200 and 4201 reachable by players (forward both for internet play)

You do **not** need Steam or a copy of Bannerlord on the server. Players need the game and the
matching Co-op mod version.

## Quick start

```bash
git clone https://github.com/Jernee/bannerlord-coop-docker.git bannerlord-coop
cd bannerlord-coop
cp .env.example .env          # edit SAVE_NAME, SERVER_PASSWORD, PUID/PGID, ...
docker compose up -d --build
docker compose logs -f
```

The first start downloads ~2.6 GB, then stops with a message asking you to accept the EULA:

1. Read `data/server/EULA.md` and `data/server/LICENSE.txt`.
2. If you agree, set `DS_ACCEPT_EULA=true` in `.env` and run `docker compose up -d`.
3. Once it's up, set `DS_ACCEPT_EULA=false` again. Your acceptance is stored in
   `data/CoopData/DedicatedServer/eula.txt`, and you'll be asked again if the terms change.

The server is ready when the log shows:

```
[DedicatedServer] SERVING — coop server up, waiting for clients
```

`docker compose ps` shows `healthy` from that point on. Players: **Co-op Sandbox → Direct →
`<your IP or hostname>`**.

## Everyday use

| Task | Command |
| --- | --- |
| Start / apply `.env` changes | `docker compose up -d` |
| Stop (saves the world first) | `docker compose stop` |
| Follow the log | `docker compose logs -f` |
| **Live console** | `docker compose exec server console` |
| Save now | `docker compose exec server console save` |
| Message players | `docker compose exec server console say "Restart in 5 min"` |
| Who's online | `docker compose exec server console players` |

## Console

**Live console** (like a game-panel console):

```bash
docker compose exec server console
```

It shows the last 50 lines of the server log, keeps following it, and sends every line you type to
the server (`help` lists the commands). Arrow keys give you history. Leave with **Ctrl-D**, `exit`,
or **Ctrl-C**. Leaving never stops the server.

**One-off commands** for scripts or cron: `docker compose exec server console <command>`. The
reply shows up in `docker compose logs`.

**Attaching** from Portainer, Dockge or the CLI works too, because the container runs with an open
TTY:

- Portainer: *Containers → bannerlord-coop → Attach console → Connect*
- CLI: `docker attach bannerlord-coop`

Detach with **Ctrl-P Ctrl-Q**. Ctrl-C is disabled there, so it can't stop the server by accident.
To stop the server, use `docker compose stop` or type `stop`.

## Settings

Everything is in `.env`; see `.env.example` for the full list with comments. The settings in
`.env` are written into `server-config.json` on every start, so `.env` is the place to change them.
Other keys in that file are left alone.

Gameplay options (difficulty, client time controls, voice, War Sails, ...) live in
`data/CoopData/DedicatedServer/mod-config.json` and are never touched by `.env`. It is created from
the server's defaults on first start. Edit it there and restart the server
(`docker compose restart`).

## Where things live

```
data/
├── server/                        official server (replaced on update)
│   └── engine/Modules/            server-side mods go here
├── CoopData/DedicatedServer/      kept across updates
│   ├── Game Saves/
│   ├── logs/                      coop-server-*.log, Coop_server.log
│   ├── server-config.json
│   ├── mod-config.json            difficulty, time controls, voice, ...
│   └── eula.txt
├── backups/                       automatic save backups before version changes
├── wine/                          Wine prefix
└── .cache/                        download cache
```

## Updating the server

1. Set `COOP_VERSION` in `.env` to the new release (or `latest`).
2. `docker compose up -d`

The container backs up `Game Saves/` and the config files to `data/backups/` before switching
versions. That matters because the new build re-saves the campaign in its own format, which the old
build can't read. Any mod folders you added under `engine/Modules` are carried over. **Players must
update their Co-op mod to the same version.**

To rebuild the image itself (new Wine, script changes): `git pull && docker compose up -d --build`.

## Mods

Copy the mod folder to `data/server/engine/Modules/<ModuleId>/`. The folder name must equal the
module's `Id`. Then list it in `.env`, in load order:

```
MODULES=RTSCamera,RTSCamera.CommandSystem
```

and run `docker compose up -d`. Every player needs the same mod at the same version.

The engine reads the `SubModule.xml` of **every** folder in `engine/Modules`, listed or not, so one
broken or half-copied mod folder crashes the server at boot (exit 5). Remove the folder to recover.

## Exit codes

| Code | Meaning |
| --- | --- |
| 4 | The Coop module in `data/server/engine/Modules/Coop` was changed; the server only runs its own build. Repair with `UPDATE_ON_START=true` for one start. |
| 5 | Engine crash (Windows access violation), at boot usually a broken folder in `engine/Modules`. |
| 6 | EULA not accepted, or the terms changed. See Quick start. |

Wine keeps only the last 8 bits of a Windows exit code, so different failures can share a number.
The container's last `[coop]` line tells you what the server actually logged.

Server logs: `data/CoopData/DedicatedServer/logs/`.

## Notes

- No Steam client runs in the container, so Steam lobby advertising is off. Players connect directly.
- The engine port (`ENGINE_PORT`, 7210) is internal and not published.
- Bannerlord Co-op is source-available, not open source. This repo only automates downloading it
  from its publisher. Don't publish an image that contains the server; its EULA forbids that.
