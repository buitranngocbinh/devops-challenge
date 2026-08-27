## 1. Stabilize first (do not “just delete”)

1. Confirm impact: `systemctl is-active nginx`, HTTP 5xx from the VIP, `df -h` / `df -i` (inodes can be 100% with `df -h` still looking fine).
2. Snapshot or at least note `df`, `lsof`, and `du` **before** deleting anything — you need a root cause, not a clean disk and a mystery recurrence at 03:00.
3. If the box is about to go read-only: rotate/truncate **only** nginx logs you can prove are huge (`truncate -s 0` on an open log file frees space **and** keeps the inode nginx still has open). Deleting the path without truncate leaves the space held until nginx reloads.

I would **not** expand the volume as the first move. That hides the leak. Expand only if you need breathing room to finish the investigation without taking the VIP down.

## 2. How I would troubleshoot

```bash
df -hT
df -i
lsblk -f
findmnt -A
sudo du -xhd1 / | sort -h
sudo du -xhd1 /var /var/log /var/cache /tmp /home /usr | sort -h
sudo lsof +L1 | awk 'NR==1 || /deleted/'
sudo lsof / | awk 'NR==1 || $7+0 > 100000000'   # open files > ~100MB
sudo journalctl --disk-usage
sudo nginx -T 2>/dev/null | head
```

Then answer, in order:

| Question | Why |
| --- | --- |
| Block vs inode exhaustion? | Different fixes |
| Which filesystem is 99% — `/`, a data disk, `/var`? | Avoid “cleaning” the wrong mount |
| Largest directories **on that mount** (`du -x`)? | Don’t follow bind mounts into a data volume |
| Space held by deleted-but-open files? | Classic nginx log rotate miss |
| Is growth still happening (`watch df`)? | Distinguishes leak vs one-off dump |
| Did someone attach extra disks that are **not** mounted? | 64 GB “box” vs 64 GB **root** |

Cloud-specific (AWS assumed): check **EBS volume size vs partition vs filesystem** (`lsblk`, `growpart` not run after a console resize is a common “we already increased the disk” ticket).

## 3. Causes I expect on an nginx-only LB

### A. Access / error logs unbounded (most likely)

**Cause:** `access_log` at `info`/`debug` for every request, no logrotate, or logrotate **copytruncate** vs nginx `reopen` misconfigured. JSON access logs at high RPS eat tens of GB/day.

**Impact:** Once the FS is full, nginx cannot write logs; depending on config it may still proxy, but `proxy_temp_path` / `client_body_temp` writes fail → **502/504**, intermittent POST failures, reload fails.

**Recovery:** Truncate the live log files, reload nginx (`kill -USR1 $(pidof nginx)` to reopen logs), install logrotate with `postrotate` USR1, drop access log level, ship logs off-box (CloudWatch agent / Fluent Bit) and keep only a few hundred MB locally. Cap with `maxsize` and a second `access_log off` on noisy location blocks (health checks).

### B. Deleted logs still held by workers (`lsof +L1`)

**Cause:** Someone `rm`’d `/var/log/nginx/access.log` without USR1. Disk stays full.

**Impact:** Same as A, plus “du looks fine, df does not.”

**Recovery:** `kill -USR1` nginx (or restart if you accept a brief blip). Do **not** restart blindly in peak if USR1 is enough.

### C. Proxy temp / client body temp filling `/var/lib/nginx` or `/tmp`

**Cause:** Large uploads buffered to disk (`client_body_buffer_size` small, big POST/PUT), upstream slow, `proxy_max_temp_file_size` default unlimited. Or a stuck request storm leaving temp files.

**Impact:** New large requests fail; GET may still work. Looks like “only some APIs are down.”

**Recovery:** Drain connections, `find /var/lib/nginx /tmp -name 'nginx*' -mtime +1`, set `proxy_max_temp_file_size`, raise memory buffers for typical payload size, point `proxy_temp_path` at a **separate** volume if uploads are a product requirement. An LB should not be a disk cache for 2 GB bodies.

### D. This is not only a load balancer (highest severity finding)

**Cause:** Someone deployed app artifacts, docker images, `apt` cache (`/var/cache/apt`), old AMIs unpacked, CI artifacts in `/home`, or **access logs copied to the box for “analysis.”** Snapshots of upstream logs. `docker system df` if Docker slipped onto the host.

**Impact:** You do not have a disposable LB; you have an undocumented app server. Patching and autoscaling stories are lies.

**Recovery:** Move that data off. If Docker images: `docker system prune` only after confirming nothing should run here. Long term: **immutable LB AMIs** or replace with **ALB/NLB**. A single 64 GB Ubuntu nginx box as the only traffic router is itself a problem.

### E. Filesystem never grown after EBS resize

**Cause:** Volume is 200 GB in the console; partition is still 64 GB.

**Impact:** “We already scaled the disk” tickets. Not actually 99% of the **volume**, 99% of the **old filesystem**.

**Recovery:** `lsblk`, `growpart`, `resize2fs`/`xfs_growfs`. Then still find why 64 GB filled — resizing is not a substitute for log offload.

## 4. What I would not expect (but would still check)

- Database data files — **wrong box**.
- `/usr` growth from a compromised miner — possible; check `crond`, unexpected processes, outbound traffic. Disk-full + nginx-only is *usually* logs, but 99% plus unknown binaries is a security incident.

## 5. Lasting fix (so this ticket does not return)

- Logs: Fluent Bit / CloudWatch Logs; local retention hours, not weeks.
- logrotate + nginx `USR1`, tested in staging.
- Alerts: disk `>70%` / `>85%`, inode `>70%`, **rate of change** (GB/hour), not only a 99% alarm (that is already late).
- Separate volume only if you must keep local logs; prefer not to.
- Autoscaling group of **stateless** LBs, or replace with ALB. One 64 GB VM as the router has no HA story.
- Config management: fail CI if `error_log debug` is in the prod snippet.

## 6. If I had to bet before SSH

**Nginx access logs (or deleted-but-open logs) on `/var`.** It is the only service, 64 GB is large for a config-only proxy, and 99% **consistent** means a continuous writer, not a one-off ISO in `/root`.
