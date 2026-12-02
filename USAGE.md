cds pg scrub-stats
```
total number of pgs: 4449
total scrub duration: 259619 sec
average scrub duration: 58 sec
total number of objects: 673149263
average number of objects per pg: 151303
total size: 2220003750197429 bytes
average pg size: 498989379680 bytes
per pool scrub duration:
  24: 259474 sec (4096 pgs, 63 sec/pg, 541991969822 bytes/pg, 164215 obj/pg, 49.33 sec std_dev)
  25: 96 sec (128 pgs, 0 sec/pg, 0 bytes/pg, 2341 obj/pg, 0.72 sec std_dev)
  26: 38 sec (32 pgs, 1 sec/pg, 134571 bytes/pg, 5850 obj/pg, 0.37 sec std_dev)
  21: 0 sec (32 pgs, 0 sec/pg, 0 bytes/pg, 0 obj/pg, 0.00 sec std_dev)
  15: 3 sec (32 pgs, 0 sec/pg, 128357019 bytes/pg, 38 obj/pg, 0.26 sec std_dev)
  14: 0 sec (32 pgs, 0 sec/pg, 128 bytes/pg, 0 obj/pg, 0.00 sec std_dev)
  16: 0 sec (32 pgs, 0 sec/pg, 0 bytes/pg, 0 obj/pg, 0.01 sec std_dev)
  17: 6 sec (32 pgs, 0 sec/pg, 309681 bytes/pg, 1083 obj/pg, 0.07 sec std_dev)
  20: 0 sec (32 pgs, 0 sec/pg, 0 bytes/pg, 2 obj/pg, 0.00 sec std_dev)
  7: 0 sec (1 pgs, 0 sec/pg, 520160352 bytes/pg, 125 obj/pg, 0.00 sec std_dev)
```


cds osd sum
```
OSD DEV TYPES: {'hdd': 0, 'hybrid': 0, 'ssd': 50}
OSD HOSTS:
 ceph-0001 (10): [0, 179, 419, 424, 429, 434, 439, 444, 449, 454]
 ceph-0002 (10): [178, 418, 423, 428, 432, 437, 442, 447, 453, 458]
 ceph-0003 (10): [177, 417, 422, 427, 433, 438, 443, 448, 452, 457]
 ceph-0004 (10): [176, 416, 421, 426, 431, 436, 441, 445, 450, 455]
 ceph-0005 (10): [175, 378, 420, 425, 430, 435, 440, 446, 451, 456]
```

cds rgw top - outputs bucket metrics (can sort by metric)
```
Bucket Name                                            Num Objects     Shards      Size (TiB)      Objects/Shard
----------------------------------------------------------------------------------------------------------------
bucket-1                                                   62,214         17           49.99           3,659.65
bucket-2                                                  448,326         37           29.50          12,116.92
bucket-3                                                      422         17           23.22              24.82
bucket-4                                                  202,075         37           22.37           5,461.49
bucket-5                                                8,016,419      10009           21.96             800.92
bucket-6                                                  305,441         37           20.93           8,255.16
bucket-7                                                   91,222         17           19.20           5,366.00
bucket-8                                                  228,727         17           18.92          13,454.53
bucket-9                                                  267,896         17           16.33          15,758.59
bucket-10                                                  11,549         17           15.07             679.35
bucket-11                                                 269,496         17           14.10          15,852.71
bucket-12                                                 198,716         17           13.89          11,689.18
bucket-13                                                 197,877         17           13.42          11,639.82
bucket-14                                                 198,345         17           13.37          11,667.35
bucket-15                                                 203,168         17           13.14          11,951.06
bucket-16                                                   6,245         17           12.61             367.35
bucket-17                                                  16,442         17           12.52             967.18
bucket-18                                                  15,526         17            9.93             913.29
bucket-19                                                 478,856         37            7.98          12,942.05
bucket-20                                                  15,939         17            5.99             937.59
```

RGW: a cluster may host several independent realms/zonegroups/zones. The
collector gathers `radosgw-admin` outputs for the default realm (historical
`radosgw_admin_info-*` names) and for every zone of every realm, plus zones
outside any realm (`radosgw_admin_info-zone-<zone>-*`, indexed in
`radosgw_admin_info-zones`). `cds rgw` and `cds rgw top` show the buckets of
all zones (`-z <zone>` to restrict to one zone).

cds rgw zones - realms/zonegroups/zones, running RGW daemons and collected buckets
```
Realm            Zonegroup        Zone                 RGWs    Buckets         Objects      Size (TiB)
------------------------------------------------------------------------------------------------------
realm-a          zg-a             zone-a                  4      1,204     380,854,757        1,011.13
realm-b          zg-b             zone-b                  2        312     235,073,587           25.93
realm-c          zg-c             zone-c                  0          -               -               -
```

cds rgw large-omap - map "Large omap object found" cluster log messages to buckets
```
Pool                           Zone         Bucket                     PG         Keys    Size (Bytes)  Object
---------------------------------------------------------------------------------------------------------------
zone-b.rgw.buckets.index       zone-b       bucket-1                66.15      250,123      61,873,520  .dir.<bucket id>.17
```

cds radosgw-admin --zone <zone> bucket stats [bucket] - per-zone radosgw-admin outputs
(`cds radosgw-admin help` lists them)

# fs perf stats in collect

`ceph_diagnostics_collect.sh` also stores a `fs perf stats` snapshot
(`fs_info-perf_stats`) for client-level workload analysis in collected
archives, when the `stats` mgr module is enabled.

# CephFS MDS Tuning Probe

`ceph_mds_probe.sh` continuously samples active MDS ranks from any admin
node (`ceph tell`) and produces timestamped time series for sizing
`mds_max_caps_per_client`, `mds_cache_memory_limit` and `max_mds`.

Every stream runs in its own background worker, so a slow or hung
`ceph tell` on one stream never delays the others, and the active MDS
set is re-discovered every `--discovery-interval` seconds, so ranks that
fail over to another daemon during a long run keep being sampled.

## Where to run it

On any node that already has the ceph CLI and an admin keyring - the one
where `ceph -s` is normally typed. No root, and no login to the MDS hosts.
That is the same requirement as `ceph_diagnostics_collect.sh`, with four
things that only matter because this one runs for a day:

- **It must reach the MDS daemons directly.** `ceph tell mds.<rank>` is not
  forwarded by a mon: the CLI takes the address out of the mdsmap and
  connects to the MDS public address. A collection that cannot do that
  produces a full day of error records, so check it first - it takes a
  second:

  ```
  ceph tell mds.$(ceph fs dump -f json |
                  jq -r '.filesystems[0].mdsmap.info[].name' | head -1) \
      perf dump | head -3
  ```

  JSON back means the path works.

- **The node has to stay up for the whole window**, and the run has to
  survive the terminal closing - see "Running it detached" below.
- **Room for the data.** A collection is hundreds of megabytes to
  gigabytes where an ordinary diagnostics archive is megabytes, even
  gzipped as it is written: about 1 GiB a day for 10 busy ranks with
  `mds_op_history_size` at 1000, ten times that with `--no-compress`.
  The archive is written next to the run directory, so count the data
  twice. The probe measures real samples before it starts and refuses if
  the estimate, archive included, does not fit in `-o`, and stops by
  itself if `-o` runs below 10% free while it runs (`MIN_FREE_PCT`) -
  `/var/log/ceph` often shares its filesystem with the mon store, and a
  mon stops when that fills up.
- **`--ssh` asks for a little more.** It reads the cephadm SSH identity
  (`ceph cephadm get-user`, `ceph cephadm get-ssh-config`,
  `ceph config-key get mgr/cephadm/ssh_identity_key`); the last one needs a
  keyring with mon `allow *`, which `client.admin` has and a restricted one
  may not. Without it the probe warns and falls back to the invoking user's
  own ssh identity, which then has to reach the MDS hosts by itself. Run it
  on the cephadm admin host - the one where `cephadm shell` is run.

Commands it needs: `ceph` and `jq` are required; `gzip`, `timeout`, `tar`,
`pigz` and `pkill` are used when present (without `gzip` the data files
are written uncompressed); `ssh`, `ssh-agent` and `ssh-add` only with
`--ssh`, and `top` (procps-ng) and `pgrep` on the MDS hosts.

## Collecting a baseline

What to hand a customer who is asked for a collection:

```
nohup ./ceph_mds_probe.sh \
    --tag baseline \
    -d 86400 \
    --ssh \
    --enable-stats-module \
    --archive \
    -o /var/log/ceph \
    > /var/log/ceph/mds-probe.out 2>&1 &
```

| option | why |
|---|---|
| `-d 86400` | 24h, to cover a whole business cycle; under 20h the caps confidence drops to MEDIUM |
| `--ssh` | the per-thread CPU of the MDS hosts. Without it the report has to say it cannot tell a CPU-bound MDS from one that is not, which is the hardest piece of evidence the max_mds decision has |
| `--enable-stats-module` | `fs perf stats` needs the mgr stats module; its previous state is restored on exit |
| `--archive` | packs the run into a tar.gz with a sha256 manifest; this is the default, kept here so the command reads the same with older versions of the script |
| `-o` | where the data lands, `/var/log/ceph` by default |

While it runs, from any other terminal:

```
./ceph_mds_probe.sh --status     # progress, sampled ranks, per-stream quality
./ceph_mds_probe.sh --stop       # each sampler finishes the call it is in
```

**Read the quality report before the cluster is handed back:**

```
cat /var/log/ceph/mds-probe-current/meta/quality-report.txt
```

`all streams clean` is the answer to look for. A `<-- CHECK` means a stream
carries error records, lines that are not JSON, or no snapshot at all, and
that is worth chasing while the cluster is still in the state that produced
them. The probe also exits non-zero when the report is not clean: 1 when
the report found something to check, 2 when the archive was not made.
The report is printed on stdout and kept in the run directory.

If the probe was killed before it could pack up (a reboot, `kill -9`), the
run directory is still complete up to that point; pack it with:

```
./ceph_mds_probe.sh --pack
```

Then send back the two files the run printed:

```
/var/log/ceph/mds-probe_baseline_<timestamp>_XXXXXX.tar.gz
/var/log/ceph/mds-probe_baseline_<timestamp>_XXXXXX.tar.gz.sha256
```

### Things worth saying out loud

- **The window has to cover the problem.** A cluster that only stalls during
  the nightly backup needs the 24h aimed at that, or the collection is a
  picture of a healthy cluster.
- **For hot directory evidence, raise the op history first.** The default
  `mds_op_history_size` is 20, so the historic ops are a very thin sample -
  a 2 minute run over four snapshots yielded 58 requests, and the
  splittability criterion wants at least 50. This is the one cluster setting
  worth changing for a collection; the probe never changes it by itself.
  It is also what makes the historic ops the biggest stream by far: a
  snapshot of a busy rank is a few MB, about 1 GiB per rank and day before
  compression and some 50 MiB gzipped; the volume estimate accounts for it.

  ```
  ceph config set mds mds_op_history_size 1000
  ceph config set mds mds_op_history_duration 3600
  # afterwards
  ceph config rm mds mds_op_history_size
  ceph config rm mds mds_op_history_duration
  ```

- **The historic ops are the slow tail, not a sample of the workload.**
  `dump_historic_ops_by_duration` returns the `mds_op_history_size`
  slowest ops of the last `mds_op_history_duration` seconds. Their op
  types say which requests are slow, not which are frequent: a workload
  of 99% lookups whose slow requests are creates shows up as creates.
  `--histops-recent` also samples `dump_historic_ops`, the same history
  in time order (the last ops to complete), which is a sample of the op
  mix, under a header of its own. It doubles the histops volume.
- **Tens of thousands of sessions**: add `-s 300`, or `--skip-sessions`. The
  cost is that the caps decision degrades to "no session data to assess".
- **Take an ordinary diagnostics snapshot too**, for the cluster context
  around the time series: `./ceph_diagnostics_collect.sh -d /var/log/ceph`.

## What it samples, and how much of it

Sample intervals: perf counters every 5s, `fs perf stats` every 30s,
`fs status`, `cache status` and `objecter_requests` every 60s,
`session ls` every 180s, historic ops, `dump_mempools` and the metadata
pool OSDs every 300s, health detail every 300s, `dump loads` every 900s
and only the top 2 levels of the tree (see below). The run
directory is created under `/var/log/ceph` (see `-o`); the script prints
its path on exit, and `<out-dir>/mds-probe-current` points at it.

Before it starts, the probe measures one sample of the biggest streams
(perf counters, sessions, fs perf stats, and historic ops extrapolated to
`mds_op_history_size`), projects the data volume of the whole run as it
will be stored and refuses to start if that would use more than 80% of
the free space in `-o`, archive included (`--force` overrides), or if
`-o` is already below `MIN_FREE_PCT` percent free (default 10;
`--force` does not override this one, use `--no-space-check`). While it
runs it stops itself when `-o` falls below `MIN_FREE_PCT` percent free.
A run stopped that way is not packed, since the archive would be
another copy of it on the same filesystem: copy the run directory off
the host, or `--pack` it once there is room. `--pack` and the pack at
the end of a run also refuse when the archive would take `-o` below
`MIN_FREE_PCT`. `--no-space-check` skips all of these checks.

`--stop` clears the run's flag file, so every sampler finishes the call
it is in the middle of instead of being killed; Ctrl-C does the same.
On exit the probe writes `meta/quality-report.txt`: records and error
records per stream, measured against the samples the intervals should
have produced. Lines that are not JSON count as errors (the analyzer
could not read them), and so does a text stream with a `!!! rc=` line -
what a failed `ceph tell` leaves in place of its output - or with no
snapshot at all. Records are checked by the prefix the probe writes them
with, which catches a record cut short; `QUALITY_STRICT=Y` parses each
one with jq instead, which also catches invalid JSON inside a record and
takes about four times as long:

```
QUALITY_STRICT=Y ./ceph_mds_probe.sh --status
```

### What sampling costs the MDS: `dump loads`

Most of what the probe asks for is cheap for the MDS: perf counters and
the op tracker are read without the big MDS lock. `dump loads` is not.
The MDS holds `mds_lock` - the lock every client request needs - while it
walks every dirfrag that has load on it, iterates its dentries and
formats each one, and only then serves the next request. On a busy rank
an unlimited dump is tens of MB of JSON, and every client request waits
for it:

- on a reef 18.2.8 cluster (54 active ranks) the unlimited dump every 5
  minutes stalled all client requests of each busy rank for 1-5 s (mean
  1.2-3.1 s), about 300 times a day per rank, and 95-100% of the stalls
  ended exactly when the `dump loads` reply went out;
- on a test rank with 21k hot directories (16 MB of JSON) client lookups
  waited up to 7.6 s (p99 4.0 s) during the unlimited dump, against
  0.2 s max with `--loads-depth 2` (160 KB), which is what they see
  without any dump.

So the probe asks for the top `--loads-depth` levels only (default 2:
`/`, `/a`, `/a/b`), every `--loads-interval` (default 900s). The load of
a dirfrag is nested: the top dirfrag of a subtree carries the load of
everything below it, so the shallow dump still names the busiest
subtrees. The walk still visits the dentries of every hot directory above the depth,
so a deeper limit costs more on a tree with large directories near the
top. With CephFS subvolumes (`/volumes/<group>/<subvolume>`) depth 3 is
what names a subvolume; take it only for a short window, or where the
subvolume directories are few. `--loads-depth -1` is the old unlimited
dump; do not use it on a production cluster. pacific does not take a
depth: the probe then turns the stream off for that daemon and says so
in `meta/errors.log` rather than fall back to the unlimited dump.

## Host CPU (`--ssh`)

```
./ceph_mds_probe.sh --tag baseline --ssh --daemonperf
```

`--ssh` samples `top -b -H` on the MDS hosts, limited to the pid of the
sampled daemon (hosts commonly run several MDS daemons), which is what
shows whether `ms_dispatch` is pinned at 100% - the evidence that decides
whether more ranks would help at all. Each 5s snapshot keeps the threads
that used CPU and the known MDS threads even when idle; each 10 minute
session starts with a `=== threads tid:start:name ...` line listing all
the daemon's threads with their start time.

The MDS thread names were changed in reef 18.2.5 and squid 19.2.3
(`MR_Finisher` became `mds-rank-fin`, `md_submit` `mds-log-submit`, ...);
the probe knows both. Before that, the cache trimming, metrics and ping
threads had no name of their own and showed up under the name of the
thread that started them - `ms_dispatch` for the first ones, `ceph-mds`
for the beacon. On those releases an `ms_dispatch` at 100% may be the
cache trimming: the dispatcher itself is the oldest `ms_dispatch` thread
in the `=== threads` line. It uses the cephadm SSH
identity (`ceph cephadm get-user`, `ceph cephadm get-ssh-config`,
`ceph config-key get mgr/cephadm/ssh_identity_key`); the private key is
loaded into an in-memory ssh-agent, or into a 0600 file on tmpfs that is
shredded on exit. Remote ceph commands run through the host's own
deployed cephadm binary, so the MDS hosts need no ceph CLI.
`--plain-ssh` uses the invoking user's own identity instead; see
"Where to run it" for what reading the cephadm identity requires.

## A/B comparison after a config change

```
./ceph_mds_probe.sh --tag after-cap-limit
```

Re-run with a different `--tag` after a config change so the two
collections can be compared.

## Probe options

| option | description |
|---|---|
| `-d, --duration <sec>` | probe duration, 0 = until stopped (default 86400) |
| `-i, --perf-interval <sec>` | perf dump interval (default 5) |
| `--fs-perf-interval <sec>` | fs perf stats interval (default 30) |
| `--fs-status-interval <sec>` | fs status interval, 0 = disable (default 60) |
| `--cache-interval <sec>` | cache status interval (default 60) |
| `--objecter-interval <sec>` | objecter_requests interval, 0 = disable (default 60) |
| `-s, --session-interval <sec>` | session ls interval, 0 = disable (default 180) |
| `--skip-sessions` | do not sample session ls (large clusters) |
| `--histops-interval <sec>` | historic ops / ops in flight interval, 0 = disable (default 300) |
| `--skip-histops` | do not sample historic ops (hot-subtree analysis) |
| `--histops-recent` | also sample `dump_historic_ops`, the time-ordered history (the op mix, where the default is the slow tail) |
| `--loads-interval <sec>` | dump loads interval, 0 = disable (default 900); it blocks the MDS while it runs, see above |
| `--loads-depth <n>` | dirfrag depth of dump loads, -1 = no limit (default 2) |
| `--mempools-interval <sec>` | dump_mempools interval, 0 = disable (default 300) |
| `--health-interval <sec>` | cluster health detail interval, 0 = disable (default 300) |
| `--osd-limit <n>` | sample this many metadata pool OSDs, 0 = disable (default 4) |
| `--osd-interval <sec>` | metadata pool OSD interval (default 300) |
| `--discovery-interval <sec>` | how often the active MDS set is re-discovered (default 60) |
| `--max-parallel <n>` | max concurrent ceph calls per stream (default 8) |
| `-f, --fs <name>` | only sample ranks of this filesystem |
| `--tag <name>` | run tag, e.g. before-max-mds-4 |
| `--ssh` | also sample per-thread CPU (`top -b -H`) on the MDS hosts |
| `--daemonperf` | also run `daemonperf` on the MDS hosts (implies `--ssh`) |
| `--plain-ssh` | use the invoking user's ssh identity instead of the cephadm one |
| `--archive` | pack the run directory into a tar.gz on exit (directory kept); the default |
| `--no-archive` | do not pack the run directory on exit |
| `--no-compress` | write the data files uncompressed (default: gzip them as they are written) |
| `--enable-stats-module` | enable the mgr stats module if it is off (needed for fs perf stats); restored on exit |
| `--no-space-check` | do not estimate the volume / check free space before starting, nor stop or refuse to pack below `MIN_FREE_PCT`% free |
| `--force` | start even if the estimate does not fit in `--out-dir` |
| `--stop` / `--status` / `--pack` | stop, inspect or (re)pack the run in `-o` |
| `--run-dir <dir>` | run directory for `--stop`/`--status`/`--pack` |
| `-o, --out-dir <dir>` | base directory for the run (default /var/log/ceph) |
| `-t, --timeout <sec>` | timeout for quick ceph operations |
| `-T, --tell-timeout <sec>` | timeout for ceph tell operations |

## Probe output layout

Data files carry the local date and roll over at midnight. The name is
taken when a sample starts, so a file can end with a few records from just
after midnight (a remote `top` session with up to 10 minutes): order the
records by `t`, not by file. A sample the probe could not take is recorded
as `{"ts","t","mds","rc","error"}` instead of being dropped, so a gap in a
stream is always explained.

Unless `--no-compress`, every data file below is written as `<file>.gz`:
each record, snapshot or `top` refresh is appended as one more gzip
member, so the files are readable at any time (`zcat`, `gzip -dcf`,
Python's `gzip.open`) and a killed probe loses at most the record being
written. Before the archive is made each file is repacked as a single
gzip stream, which saves another third.

```
<run-dir>/run/                        pid, running flag, internal state
<run-dir>/meta/                       run info, fs dump, mds metadata,
                                      effective per-daemon MDS options,
                                      perf schemas, mds set changes,
                                      cluster log, quality report
<run-dir>/fs-perf-stats.<day>.jsonl   per-client workload snapshots
<run-dir>/fs-status-<fs>.<day>.jsonl  per-rank req/s, cache, standby list
<run-dir>/health.<day>.jsonl          cluster health detail
<run-dir>/perf-<mds>.<day>.jsonl      raw perf counters
<run-dir>/objecter-<mds>.<day>.jsonl  MDS -> OSD requests in flight
<run-dir>/session-<mds>.<day>.jsonl   per-session caps
<run-dir>/loads-<mds>.<day>.jsonl     balancer / subtree load (top
                                      --loads-depth levels)
<run-dir>/mempools-<mds>.<day>.jsonl  cache memory accounting
<run-dir>/cache-<mds>.<day>.log       cache status snapshots
<run-dir>/histops-<mds>.<day>.log     historic ops by duration (+ the
                                      recent ones with --histops-recent) + ops in
                                      flight (hot-subtree candidates)
<run-dir>/osd-perf-<osd>.<day>.jsonl  metadata pool OSDs, filtered perf
<run-dir>/osd-histops-<osd>.<day>.log metadata pool OSDs, slow ops
<run-dir>/host-<mds>.<day>.log        per-thread CPU on the MDS host (--ssh)
<run-dir>/daemonperf-<mds>.<day>.log  daemonperf on the MDS host
```

`meta/options-<mds>.json` holds the value every option is really running
with on that daemon (`config show-with-defaults`), which a rank level
override or a runtime `config set` makes different from what
`ceph config get mds <opt>` reports.
