# DockerLift

Move one or more Compose projects from this host (Server A) to another host (Server B). The source projects are stopped and left in place. Each backup stays on Server A until you delete it. A keyword that matches several projects migrates every one of them, in full, one at a time.

The script follows this sequence:

1. Ask for a container name or keyword.
2. Search running and stopped containers on Server A.
3. Show the matches.
4. Identify every matched Compose project and its service dependencies. When the keyword matches several projects, migrate each of them in sorted order.
5. Discover every container, named volume, bind mount, network, Compose file, environment file, and image in the project.
6. Stop only that project.
7. Back up its configuration and data.
8. Copy the backup to Server B over SSH.
9. Restore volumes, bind mounts, environment files, and project files.
10. Recreate the containers from the saved images, without pulling or rebuilding.
11. Wait until containers are running and healthy, and until every published TCP port accepts a connection.
12. Keep the Server A backup. Nothing on Server A is deleted.

## Requirements

Server A and Server B can each be Linux or Windows.

On Linux, run the script as root. On Windows, run it from Git Bash. Docker Desktop does not need an Administrator shell. Both hosts need:

- bash 4.4 or newer
- Docker Engine with the Compose plugin 2.13 or newer, including the 5.x plugin (`docker compose up --pull`)
- tar (GNU tar on Linux, GNU tar or bsdtar on Windows), sha256sum, and SSH
- `flock` on Linux, so two migrations of the same project cannot run at once
- rsync when it is installed; otherwise the backup is copied with tar over SSH
- On Linux, SSH to Server B as root, or as a user in the `docker` group, using a key (`BatchMode`, no password prompt)
- On Windows, SSH to a user who can run Docker, with bash on that user's PATH

The Linux backup on Server A is kept in `/var/backups`. The Windows backup is kept under `%ProgramData%\docker-compose-migration`, or under your home directory if that folder is not writable. Docker Desktop stores named volumes inside its Linux VM, so volume copy uses a local image that contains `tar`, such as busybox or alpine. The script does not pull that image.

## Server B

The script connects with a key and never asks for a password. `ssh -o BatchMode=yes user@server-b 'docker info >/dev/null'` must succeed before you start.

On Linux, the SSH user is root or a member of the `docker` group. After adding the group, open a new SSH session so the membership applies. Root keeps the Server B backup in `/var/backups` and uses `/opt/docker-migrations/<project>` as the default project directory. Any other user keeps the backup in `~/docker-compose-migration` and uses `~/docker-migrations/<project>`.

The project directory must be missing or empty, and that user must be able to create files in it. For a path such as `/opt/motorsiot`, create it and change its owner to the SSH user before you start. The script checks that before it stops anything on Server A. If the directory already contains a file or subdirectory, the preflight names that entry and stops. Move it aside, or pick another directory. Server B must not already have a Compose project or named volume with the same name.

Absolute bind mounts and environment files outside the project are written to the same path by the Docker daemon. Each of those paths must be missing, or an empty directory. Named volumes are restored through Docker too, so Server B needs a local image that contains `tar`. External networks that use a custom driver or custom options must already exist. Plain bridge networks are created if they are missing. On Windows the default project directory is `C:/docker-migrations/<project>`.

## Run

```bash
sudo bash ./docker-compose-cold-migration.sh
sudo bash ./docker-compose-cold-migration.sh --verbose
```

You will be asked for:

- a container name or keyword
- the Server B SSH target, such as `root@192.0.2.20` or `ops@192.0.2.20`
- the SSH port (default 22)
- the project directory on Server B. The suggested path is `/opt/docker-migrations/<project>` for root, `~/docker-migrations/<project>` for any other Linux user, and `C:/docker-migrations/<project>` on Windows

Type `YES` to stop the project and start the copy. Any other answer cancels before anything is stopped.

For an unattended run, set `MIGRATE_MATCH`, `MIGRATE_SSH_TARGET`, and optionally `MIGRATE_SSH_PORT`, `MIGRATE_DEST_PROJECT`, `MIGRATE_HEALTH_TIMEOUT` (seconds, default 90), `MIGRATE_ASSUME_YES=YES`, and `MIGRATE_VERBOSE=1`.

`--verbose` (or `-v`, or `MIGRATE_VERBOSE=1`) prints each `docker`, `ssh`, `rsync`, and `tar` command. It also traces the commands that run on Server B, and shows rsync progress.

IPv6 literals are not accepted as the SSH host. Use a hostname.

## What is copied

- Compose files and the rest of the project directory, including `.env`
- Environment files referenced by `env_file`, including ones outside the project directory
- Named volumes that use the local driver with no extra options
- Bind mounts. Mounts inside the project directory are restored under the new project path. Mounts outside it are restored to the same absolute path. A non-root SSH user writes those paths through the Docker daemon
- The images the containers are actually running

In-project bind data is stored once, in the bind archive, not again inside the project archive. `tmpfs` mounts and the Docker socket are not copied. Compose recreates `tmpfs`, and Server B already has its own Docker socket.

## What is not copied

- Container logs, Docker daemon configuration, firewall rules, DNS, and cron
- Swarm services, volume plugins, and local volumes with driver options such as NFS
- Anonymous volumes
- Secrets that are not files in the project directory or a bind mount

Compose-managed networks are recreated by `docker compose up`. Built-in `bridge`, `host`, and `none` networks are not migrated.

## Verification

After the containers are recreated, the script polls Server B until the timeout. A container that was running on Server A must be running on Server B, with its health check `healthy` or absent. An exit, including exit 0, is not success for that service. A container that was already stopped on Server A can pass as a one-shot when it exits 0. Published TCP ports must accept a connection on Server B. UDP ports are reported and not probed. A process that dies or fails its health check as it starts is checked again until the timeout. Once every container looks good, the script keeps watching for 10 seconds so a crash immediately after startup still fails verification.

Exit 0 means verification passed. Exit 2 means the data was restored but verification failed. Exit 1 means the migration did not finish. In every case the source containers, volumes, and backup are kept.

Timestamps in the log are the source server's local time.

## Rollback

The script prints a `docker compose ... start` command for the original project directory. That starts the stopped containers on Server A. Do not start them while Server B is serving the same data.

## Tests

The tests use fake `docker`, `ssh`, and `rsync` binaries. They do not need a Docker daemon. ShellCheck and Python 3 must be on `PATH`. The migration cases run the script as root and write under `/var/backups`, so `sudo` must succeed without a password (`sudo -n`).

```bash
bash ./tests/run-tests.sh
```
