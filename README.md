# planetrack-feed

Feed client for [PlaneTrack.ai](https://planetrack.ai), an independent flight tracker (a commercial service with a free tier).

It sends the Beast data and the MLAT timing of an ADS-B receiver you already run to PlaneTrack. It runs next to FlightAware, Flightradar24, adsb.fi, adsb.lol, airplanes.live or any other feed and changes nothing for them. No account or key is needed to start.

## Install

On the machine that runs your decoder (readsb, dump1090-fa, PiAware):

```bash
curl -sSL https://planetrack.ai/install.sh | sudo bash
```

The file served at that address is the `install.sh` of this repository. If you prefer to read it first:

```bash
git clone https://github.com/tristanmunday/planetrack-feed.git
sudo bash planetrack-feed/install.sh
```

The installer asks whether to turn on MLAT (this needs the exact position of your antenna) and then works unattended. The first run builds two small programs from source, which takes a few minutes, longer on older Pis. At the end it prints a status link for your station.

Supported systems: Raspberry Pi OS and Debian 12 and 13, Ubuntu 22.04 and 24.04 (apt and systemd). On other apt-based systems it asks before going on. Systems without apt or systemd are not supported: use one of the Docker routes below. About 350 MB of free disk space is needed for the build.

## What it installs

| Item | What it is |
|---|---|
| `planetrack-feed.service` | [readsb](https://github.com/wiedehopf/readsb) in network-only mode. It reads Beast data from your decoder (normally `127.0.0.1:30005`) and sends it to `feed.planetrack.ai:30004` |
| `planetrack-mlat.service` | [mlat-client](https://github.com/wiedehopf/mlat-client), connected to `feed.planetrack.ai:31090`. Only when MLAT is turned on |
| `/etc/default/planetrack` | Your settings. Readable by root and the service user only, because it holds the antenna position |
| `/usr/local/share/planetrack/` | The built programs, the station UUID (`planetrack-uuid`), `update.sh`, `uninstall.sh` and the install log |

Both services run as the unprivileged system user `planetrack`. They only make outgoing connections and open no listening ports. readsb and mlat-client are built from pinned commits; the commit ids are at the top of `install.sh`.

## Your station

Each station is identified by a UUID. The installer creates one on the first run and reuses it afterwards. The link it prints at the end,

```
https://planetrack.ai/myip?uuid=YOUR-UUID
```

shows whether PlaneTrack is receiving your data. Signing in on that page links the station to a PlaneTrack account. That is optional; a linked station gets PlaneTrack Premium free for as long as it feeds.

## Options

```
--no-mlat             set up the Beast feed only
--lat DEG --lon DEG   antenna position in decimal degrees (5 decimals is best)
--alt METERS          antenna altitude above sea level (add ft for feet: 394ft)
--name NAME           station name for MLAT (letters, digits, - and _)
--input HOST:PORT     Beast source (default: detected, normally 127.0.0.1:30005)
--yes                 answer yes to confirmations (for scripted installs)
--update              rebuild/refresh using the saved settings, no questions
--reinstall           rebuild readsb and mlat-client even if they are current
--verbose             show build output on screen
--help                this text
```

Options go after `-s --`. An install without questions:

```bash
curl -sSL https://planetrack.ai/install.sh | sudo bash -s -- --lat 51.47002 --lon -0.45429 --alt 25 --name heathrow-north
```

### Decoder on another machine

The feed client does not have to run on the receiver itself. Any Debian or Ubuntu machine on the same network can read the Beast output of the receiver:

```bash
curl -sSL https://planetrack.ai/install.sh | sudo bash -s -- --input 192.168.1.50:30005
```

## Check, update, remove

```bash
sudo systemctl status planetrack-feed planetrack-mlat
sudo journalctl -u planetrack-feed -u planetrack-mlat -n 50
curl -sSL https://planetrack.ai/install.sh | sudo bash -s -- --update
sudo bash /usr/local/share/planetrack/uninstall.sh            # keeps the station UUID
sudo bash /usr/local/share/planetrack/uninstall.sh --purge    # removes it as well
```

Running the installer again is safe: it offers your saved settings as defaults and keeps the station UUID.

## Other ways to feed PlaneTrack

You do not need this installer if your setup already has PlaneTrack built in:

| Setup | How |
|---|---|
| [docker-adsb-ultrafeeder](https://github.com/sdr-enthusiasts/docker-adsb-ultrafeeder) | Add `adsb,feed.planetrack.ai,30004,beast_reduce_plus_out,uuid=YOUR-UUID;mlat,feed.planetrack.ai,31090` to `ULTRAFEEDER_CONFIG` |
| [adsb.im](https://adsb.im) feeder image, v3.0.15 or later | Tick PlaneTrack under Data Sharing |
| [docker-fr24feed-piaware-dump1090](https://github.com/Thom-x/docker-fr24feed-piaware-dump1090), 2.11.0 or later | Set `SERVICE_ENABLE_PLANETRACK=true` |

More detail: <https://planetrack.ai/feed.html>

## What is sent

- The aircraft messages your decoder outputs, in Beast format, with the station UUID.
- With MLAT on: message timing, plus the antenna position, altitude and station name you entered.

The feed sends nothing else from the machine.

## License and credits

MIT, see [LICENSE](LICENSE) and [NOTICE](NOTICE). Parts of the installer (UUID handling, the readsb feed options, the mlat-client build steps and the decoder hints) are adapted from [airplanes-live/feed](https://github.com/airplanes-live/feed) and [adsbfi/adsb-fi-scripts](https://github.com/adsbfi/adsb-fi-scripts), both MIT.

readsb and mlat-client are GPL-3.0-or-later. The installer downloads their source from GitHub and builds it on your machine; this repository does not contain or redistribute their code.

## Questions

Open an issue here or write to support@planetrack.ai.
