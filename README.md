# maldet-rotate

Scheduled malware scans for [Linux Malware Detect (maldet)](https://github.com/rfxn/linux-malware-detect) that cover a whole system, extra drives included, without slowing the computer down during the day.

Instead of one huge scan, the system is split into **parts** that are scanned a few at a time each night, in rotation, until everything has been covered. After that, scans are **incremental**: only files that are new or changed since a part's last complete scan get checked.

## Why this script exists

A full maldet scan of my system with its extra drives took about 34 hours, slowed everything down while it ran, and stopped whenever the computer did. maldet's own cron job only scans recently changed files in a few places. I wanted every file checked regularly, but only at night, with:

- **No daytime slowdown.** Scans run at full speed early in the morning and drop to idle priority if they're still going past a deadline.
- **No wasted work.** A file is scanned again only if it's new or changed, plus a full rescan every 90 days so old files meet new signatures.
- **No surprise quarantines of system files.** Your own files are quarantined when they're flagged; root-owned files are only reported, because quarantining a system file can break the system.

## How it works

- **Parts:** `/etc/maldet-rotate/parts.list` lists what to scan, one part per line (for example `/usr/lib`, or every folder on a drive as its own part). Each night the timer starts at 3:30 AM and scans parts in order until **05:00**. A part that's still running at 05:00 finishes at idle priority. When every part is done, a new cycle starts.
- **Incremental scans:** the first scan of each part is complete. After that, only files whose change time (ctime) is newer than that part's last complete scan are listed and passed to maldet (`maldet -f`). Using ctime means files copied or moved in with old dates are still caught. Every part gets a full rescan at least every 90 days.
- **Two passes per part:**
  1. Files owned by users: scanned with your normal maldet config (quarantine on).
  2. Root-owned files: scanned with quarantine **off**, so hits are reported and emailed but never moved.
- **Real-time monitoring is paused** (`maldet.service`, maldet's inotify monitor) while a scheduled scan runs, so the two don't fight over the disk. When the scan finishes, monitoring restarts, and anything that arrived in the watched folders in the meantime gets a catch-up scan.
- **Unplugged drives** are skipped and logged. Their part isn't marked as completely scanned, so nothing gets missed later.
- **maldet's exclusions are respected** in incremental lists: `ignore_paths` (folder paths or regexes), `ignore_file_ext`, and `scan_max_filesize`.
- **A second schedule:** `maldet-steam.service` scans the folders in a second list (`steam.list`, e.g. game libraries) once a week, with its own state, so big folders that rarely change stay out of the nightly rotation.

## Requirements

- Linux with **systemd** (written and tested on Arch Linux)
- **maldet 2.x**, installed from [its GitHub](https://github.com/rfxn/linux-malware-detect) (`git clone`, then `sudo ./install.sh`). maldet's `-f` / `--file-list` option is needed for incremental scans; without it every scan is a full one.
- **ClamAV** with `clamd` running is strongly recommended as maldet's scan engine (`clamav-daemon.service`)
- Standard tools: bash, GNU findutils, gawk or another awk, util-linux (`flock`, `ionice`, `renice`)
- Email alerts for hits are maldet's own (`email_alert` / `email_addr` in `conf.maldet`), so mail sending must work for root (e.g. msmtp or postfix)

## Setup

**1. Install**

```bash
sudo install -Dm 755 maldet-rotate.sh /usr/local/sbin/maldet-rotate.sh
sudo install -Dm 644 systemd/maldet-rotate.service systemd/maldet-rotate.timer \
                     systemd/maldet-steam.service systemd/maldet-steam.timer -t /etc/systemd/system/
sudo install -Dm 644 examples/parts.list         /etc/maldet-rotate/parts.list
sudo install -Dm 644 examples/steam.list         /etc/maldet-rotate/steam.list
sudo install -Dm 644 examples/maldet-rotate.conf /etc/maldet-rotate/maldet-rotate.conf
```

**2. Edit the lists and settings**

- `/etc/maldet-rotate/parts.list` and `steam.list`: replace `alice` with your user name and add your extra drives. Don't need the weekly list? Skip the `maldet-steam` units.
- `/etc/maldet-rotate/maldet-rotate.conf`: set `SCAN_USER` to your user name; change `DEADLINE` or `FULL_EVERY_DAYS` if you like.
- Paths containing spaces must be reached through a glob (`each:` lines or a `*`), because paths on a line are separated by spaces.

**3. Check maldet's config** (`/usr/local/maldetect/conf.maldet`). The two passes assume:

| Setting | Value | Why |
| --- | --- | --- |
| `scan_ignore_root` | `"1"` | Pass 1 skips root-owned files; pass 2 covers them |
| `quarantine_hits` | `"1"` | Hits in your files are quarantined (pass 2 always turns it off) |
| `email_alert`, `email_addr` | `"1"`, your address | So you hear about hits |
| `scan_clamscan` | `"1"` | Use ClamAV as the engine |

**4. Test, then turn it on**

```bash
sudo maldet-rotate.sh --list       # every part, and which are done this cycle
sudo maldet-rotate.sh --dry-run    # what the next run would scan
sudo systemctl daemon-reload
sudo systemctl enable --now maldet-rotate.timer maldet-steam.timer
systemctl list-timers 'maldet*'
```

To run a first part right away: `sudo systemctl start maldet-rotate` (follow it with `journalctl -fu maldet-rotate`). Run outside the scheduled window, it scans one part only.

## Usage

| Command (as root) | What it does |
| --- | --- |
| `maldet-rotate.sh` | Scan parts until the deadline (one part if started after it) |
| `maldet-rotate.sh --dry-run` | Show what the next run would scan; change nothing |
| `maldet-rotate.sh --list` | Every part, whether it's done this cycle, and its last complete scan |
| `maldet-rotate.sh --reset` | Start a new cycle (forget which parts are done) |
| `maldet-rotate.sh --full` | Make this run's scans full instead of incremental |
| `maldet-rotate.sh --all` | Scan every part now, ignoring the deadline and rotation |
| `maldet-rotate.sh --resume-monitor` | Restart real-time monitoring if a scan left it paused |
| `--parts FILE --state DIR` | Use another parts list and state folder (how `maldet-steam` works) |

Logs: `journalctl -u maldet-rotate` and `journalctl -u maldet-steam`. Scan reports: `sudo maldet --report list`.

## Maintenance

- **Check progress now and then:** `sudo maldet-rotate.sh --list`. If one part regularly runs far past the deadline, split it into more lines in `parts.list`.
- **After adding a drive or folder:** add it to `parts.list`. New parts get a full first scan automatically.
- **Force a full rescan of everything** on the next runs: `sudo rm -r /var/lib/maldet-rotate/stamps` (and `/var/lib/maldet-steam/stamps`).
- **False positives:** exclude them in maldet itself (`ignore_paths`, `ignore_sigs`), not here; this script follows maldet's exclusions.
- **Changing the schedule:** edit `OnCalendar=` in the timers, and `DEADLINE` in the conf to match. Then `sudo systemctl daemon-reload`.
- **Updating the script:** replace `/usr/local/sbin/maldet-rotate.sh`; the state in `/var/lib/maldet-rotate` carries over.

## Troubleshooting

- **The computer is slow in the morning:** a part ran past the deadline. It's at idle priority by then; check with `pgrep -af 'maldet|clamscan|clamdscan'`, and split that part.
- **Real-time monitoring is off after a crash or reboot:** `sudo maldet-rotate.sh --resume-monitor`, or `sudo systemctl start maldet`.
- **"previous scan still running; skipping this run":** the last run hadn't finished. Normal now and then; often means a part is too big.
- **"this maldet has no --file-list option":** upgrade to maldet 2.x for incremental scans.
- **"skipping … (not present — drive unplugged?)":** that drive wasn't mounted. Its part will be completely scanned on a night it is.

## Files

| Path | Contents |
| --- | --- |
| `/usr/local/sbin/maldet-rotate.sh` | The script |
| `/etc/maldet-rotate/parts.list`, `steam.list` | What to scan |
| `/etc/maldet-rotate/maldet-rotate.conf` | Optional settings |
| `/var/lib/maldet-rotate/`, `/var/lib/maldet-steam/` | Rotation progress (`done`) and last-scan stamps (`stamps/`) |
| `/etc/systemd/system/maldet-{rotate,steam}.{service,timer}` | Schedules |

## About this code

- **Written with Claude**, Anthropic's AI assistant, for my own Arch Linux machine, then tested and used there before being shared.
- **Personal details have been removed:** my usernames, email addresses, passwords and API keys are not in these files. Anything that needs your own details (email address, user name, folders, keys) is a setting you fill in yourself.
- Read the script before running it, as you should with any script from the internet, especially one that runs as root.

## License

GPL-3.0-or-later. See `LICENSE`.
