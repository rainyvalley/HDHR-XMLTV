# HDHR-XMLTV

Downloads the TV guide for your HDHomeRun tuner and serves it as an XMLTV file at one URL, so Plex, Jellyfin or any other XMLTV client can use it.

It reads the tuner's login token, downloads the guide from SiliconDust, and refreshes it about once a day.

## Requirements

- An HDHomeRun tuner on your local network.
- Docker with Docker Compose.
- The Docker host must reach the tuner over HTTP and `https://api.hdhomerun.com` over the internet.

## Install

1. Get the code:

       git clone https://github.com/rainyvalley/HDHR-XMLTV.git
       cd HDHR-XMLTV

2. Create a file named `.env` next to `docker-compose.yml` with your tuner's address:

       DEVICE_IP=<tuner-ip>

3. Build and start it:

       docker compose up -d --build

4. Check that the guide is served (it can take a few seconds after the first start):

       docker logs -f hdhr-xmltv
       curl -s http://localhost:8088/guide.xml | head -c 300

The container shows **healthy** in `docker ps` once the guide is served.

## Configuration

Settings are environment variables. `docker-compose.yml` passes only `DEVICE_IP` and `TZ` from `.env`. To change any other setting, add it to the `environment:` block of the service in `docker-compose.yml`.

| Variable | Default | What it does |
|---|---|---|
| `DEVICE_IP` | none (required) | Address of your HDHomeRun tuner. |
| `DEVICE_URL` | `http://$DEVICE_IP` | Full tuner URL. Used instead of `DEVICE_IP` when set. Use it for an IPv6 address (with brackets) or a non-standard port. With the compose file, `DEVICE_IP` must still be set. |
| `PORT` | `8088` | Port the web server listens on inside the container. Must be above 1024. |
| `SERVE` | `1` | `1` starts the web server; `0` only fetches the guide to disk. Accepts `1/0`, `true/false`, `yes/no`, `on/off`. |
| `RUN_ONCE` | `0` | `1` fetches the guide once and exits. Same accepted values as `SERVE`. |
| `API_BASE` | `https://api.hdhomerun.com` | SiliconDust guide API address. Must start with `https://`. |
| `DATA_DIR` | `/data` | Data directory inside the container. The guide is written to `$DATA_DIR/www/guide.xml`. |
| `MAX_FILESIZE` | `268435456` | Largest guide accepted, in bytes (256 MiB). A larger download is rejected and the current guide is kept. |
| `TZ` | `America/Los_Angeles` | Timezone used in log lines. Can be set in `.env`. |

Other options in `docker-compose.yml`:

| Option | Default | What it does |
|---|---|---|
| `ports:` | `"8088:8088"` | Host port the guide is published on. If you change `PORT`, change the right-hand side to match. |
| `volumes:` | `./data:/data` | Where the guide is stored on the host. If you change `DATA_DIR`, mount a host folder at the new path, for example `- ./guide:/data2` with `DATA_DIR: /data2`. The container's root filesystem is read-only, so `DATA_DIR` must be on a mounted volume. |
| `user:` | not set | Run as a specific `"uid:gid"` that already owns the data folder. When not set, the container starts as root, sets the data folder owner to uid/gid 10001 and runs as that user. |
| `mem_limit`, `pids_limit` | `512m`, `256` | Memory and process limits. Keep `mem_limit` above `MAX_FILESIZE`. |

## Usage

Point your media server at `http://<docker-host>:8088/guide.xml`.

- **Plex** (Plex Pass): during DVR setup, click **Have an XMLTV program guide on your server?** and enter the URL. To add XMLTV to an existing DVR, delete the DVR and set it up again.
- **Jellyfin**: **Live TV** -> **TV Guide Data Providers** -> **XMLTV**, then enter the URL.

The guide covers 2 days without an HDHomeRun DVR subscription and 14 days with one. See the [SiliconDust documentation](https://github.com/Silicondust/documentation/wiki/XMLTV-Guide-Data).

The guide is refreshed at a random time every 20-28 hours. After a restart, the download is skipped if the guide is less than 20 hours old. A new download replaces the guide only if it is complete XMLTV; otherwise the current guide is kept.

To fetch the guide once without starting the web server:

    docker compose run --rm -e RUN_ONCE=1 hdhr-xmltv

Do not put `RUN_ONCE` in the service's `environment:` block: the service uses `restart: unless-stopped`, so the container would restart after every run.

## Security

- Port 8088 has no login. Only `guide.xml` is served. Do not publish the port to the internet; keep it on your local network.
- The container runs with a read-only root filesystem, `no-new-privileges`, and most capabilities dropped. The fetcher runs as uid/gid 10001.
- Keep `API_BASE` on `https://`: the tuner's token is sent to it.

## Updating

    cd HDHR-XMLTV
    git pull
    docker compose up -d --build

The guide in `./data` is kept.

## Troubleshooting

| Log line | Meaning | What to do |
|---|---|---|
| `published .../guide.xml` | The guide is ready. | Nothing. |
| `next fetch in N s` | Time until the next download. | Nothing. |
| `ERROR: DEVICE_IP is not set` | No tuner address was given. | Set `DEVICE_IP` in `.env`. |
| `can't reach tuner` | The tuner did not answer at `DEVICE_IP`. | Check the address, that the tuner is on, and that the Docker host can reach it. |
| `no DeviceAuth in discover.json` | The tuner answered but did not give a token. | Check that `DEVICE_IP` points at an HDHomeRun. |
| `XMLTV download failed` | The guide download from SiliconDust failed. | Check the host's internet access. It retries automatically. |
| `response doesn't look like complete XMLTV, keeping old guide` | The download was incomplete or invalid. | Wait for the retry. |
| `retrying in N min` | A fetch failed. Retries start at 15 min and double up to 6 hours. | Fix the cause in the line above it. |
| `can't chown /data` | The container could not take ownership of the data folder. | On the host run `chown -R 10001:10001 ./data`, or set `user:` to the folder's owner. |
| `could not start the HTTP server` | The port is in use or not above 1024. | Pick another `PORT`. |

The container shows **starting** or **unhealthy** in `docker ps` until the first fetch succeeds.

## License

BSD 2-Clause. See [LICENSE](LICENSE).

---

## A note on AI assistance

Most of this project — code, configuration, and documentation — was written with the help of generative AI. Everything in here was reviewed, tested against real hardware, and corrected by a human before being committed; nothing was accepted on the model's say-so.
