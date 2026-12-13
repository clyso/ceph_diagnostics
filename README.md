# Which script do I run?

| Your cluster | Run | Where |
|---|---|---|
| Deployed with cephadm, or packages | `ceph_diagnostics_collect.sh` | Any host where the `ceph` CLI works with the admin keyring |
| Deployed with Rook | `ceph_diagnostics_rook_collect.sh` (with `ceph_diagnostics_collect.sh` next to it) | Any machine where `kubectl` (and ideally `helm`) reaches the cluster; it runs the Ceph collector in the toolbox pod itself |
| Per-node logs and daemon state (cephadm) | `ceph_diagnostics_node_collect.sh` | Each Ceph host you are asked about |
| CephFS MDS tuning | `ceph_mds_probe.sh` | See [below](#cephfs-mds-tuning-probe) |

Each script writes one tarball to `/tmp` and prints its path at the end;
send that file. Sensitive values (keys, passwords, tokens) are censored
by default.

# Ceph Diagnostics

This repository contains `ceph_diagnostics_collect.sh` script that
collects ceph diagnostic information and stores it in a tarfile.

## What is being collected ?

The script collects information at the cluster level and some at the
daemon level. By default the script assumes that ceph config file is
in /etc/ceph/ceph.config.

Ceph diagnostic collect script collects all information and puts the
result of every command in a file and forms a tarball of all the files
in /tmp folder.

## How to execute ?

Normally it is just enough to download and execute the script:
```
./ceph_diagnostics_collect.sh
```

There are options that one might want to set to collect more info or
specify ceph config location. To get information about all options
available run:
```
./ceph_diagnostics_collect.sh -h
```

## How to analyse ?

There is ceph_diagnostics_show tool that may be useful for analyzing
collected data. See ceph_diagnostics_show/README.md for details.

# Rook Diagnostics

For a Ceph cluster deployed with Rook, `ceph_diagnostics_rook_collect.sh`
collects the Kubernetes side, and runs `ceph_diagnostics_collect.sh` in the
Rook toolbox pod for the Ceph side. Both end up in one tarball.

## What is being collected ?

- Kubernetes version, nodes (labels, zones, instance types, capacity,
  allocated resources), StorageClasses, CSI drivers, and a one-line summary
  of every PV and PVC.
- Helm values (user-supplied and computed) and history of the `rook-ceph`
  and `rook-ceph-cluster` releases, if `helm` is installed.
- All Rook custom resources (`CephCluster`, `CephBlockPool`,
  `CephFilesystem`, `CephObjectStore`, ...).
- In the Rook namespace(s): pods, deployments, daemonsets, jobs, services,
  PVCs, PDBs, events, the Rook ConfigMaps (`rook-config-override`,
  `rook-ceph-operator-config`, ...), the operator log, and the previous log
  of any restarted container.
- The log (current and previous) of the pod of every daemon that has a
  recent crash report, and of any daemon named with `--daemon`, e.g.
  `--daemon osd.12`. A pod that was deleted or scaled to 0 has no log left
  in Kubernetes: send that from your log aggregator.
- The cluster and audit log as far back as a mon pod's log goes (48 hours by
  default); `ceph log last` covers only a few hours on a large cluster.
- Per storage node, through one running OSD pod: kernel version and command
  line, CPU microcode, block devices and device-mapper tables, kernel log
  lines about hardware and I/O errors, and SMART health of the drives.
  `--skip-node-info` turns this off.
- The output of `ceph_diagnostics_collect.sh`, run in the toolbox pod
  (`ceph_collect.tar.gz` inside the archive).

It only reads. Secrets are never fetched (only their names), and values
that look like passwords, keys or tokens in Helm values and logs are
censored unless `--uncensored` is given.

## How to execute ?

Download both scripts into the same directory on a machine where `kubectl`
(and ideally `helm`) can reach the cluster, then:
```
./ceph_diagnostics_rook_collect.sh
```

The Rook toolbox must be running for the Ceph side
(`toolbox.enabled: true` in the `rook-ceph-cluster` chart). If the cluster is
not in the `rook-ceph` namespace, or the operator runs in another namespace,
use `-n` and `-o`; `-k` selects a kubeconfig context. Run
`./ceph_diagnostics_rook_collect.sh -h` for all options.

Example, for a cluster in the default `rook-ceph` namespace:
```
curl -LO https://raw.githubusercontent.com/clyso/ceph_diagnostics/main/ceph_diagnostics_collect.sh
curl -LO https://raw.githubusercontent.com/clyso/ceph_diagnostics/main/ceph_diagnostics_rook_collect.sh
chmod +x ceph_diagnostics_*.sh
./ceph_diagnostics_rook_collect.sh
# ... result: /tmp/rook-collect_20261202_184400-AbC.tar.gz
```

It takes about a minute on a small cluster. The archive contains the
Kubernetes data as plain files and the Ceph data as `ceph_collect.tar.gz`.
Without a running toolbox it still collects the Kubernetes side and says
how to get the Ceph side. Running `ceph_diagnostics_collect.sh` on a host
without a Ceph config but with `kubectl` access to a Rook cluster points
you to this script.

What it needs: `kubectl` with read access to the cluster (get/list on
most resources, `pods/log`, and `pods/exec` in the Rook namespace for the
toolbox step), `helm` for the Helm values, and `sh`, `sed` and `tar`
(Linux or macOS).

# Ceph Node Diagnostics

This repository also contains `ceph_diagnostics_node_collect.sh`
script that collects a ceph node diagnostic information and stores it
in a tarfile.

## What is being collected ?

The script collects OS and ceph specific information that can be found
on the node the script is running at. The information includes logs,
perf stats, configuration and other useful output for all ceph daemons
on this node.

The script is suppposed to be executed on cephadm deployed cluster.

## How to execute ?

Just download and execute the script:
```
./ceph_diagnostics_node_collect.sh
```

## How to analyse ?

There is ceph_diagnostics_node_show tool that may be useful for analyzing
collected data. See ceph_diagnostics_node_show/README.md for details.

# CephFS MDS Tuning Probe

`ceph_mds_probe.sh` continuously samples active MDS ranks from any admin
node (`ceph tell`) and produces timestamped time series (fs perf stats,
perf counters, cache status, per-session caps, objecter requests,
balancer load, historic ops, health details, and the OSDs carrying the
metadata pool). It is meant for sizing decisions such as
`mds_max_caps_per_client`, `mds_cache_memory_limit` and `max_mds`; run
it for at least 24h, re-run with a different `--tag` after a config
change, and compare the runs:

```
./ceph_mds_probe.sh --tag baseline
./ceph_mds_probe.sh --tag after-cap-limit
```

Each stream samples in its own worker, so one slow `ceph tell` cannot
starve the others, and the active MDS set is re-discovered while the
probe runs, so a rank that fails over to another daemon keeps being
sampled. Samples that fail are recorded with their error instead of
being dropped, and the run ends with a data quality report. The data
files are gzipped as they are written, and the run is packed into a
tar.gz with a sha256 manifest when it ends.

With `--ssh` the probe also samples the per-thread CPU of every MDS
daemon (`top -b -H` on the daemon's own pid) and, with `--daemonperf`,
`daemonperf` on the MDS hosts, using the cephadm SSH identity; the
private key stays in memory. All cluster sampling is read-only: apart
from the optional `--enable-stats-module` (which is restored on exit),
the script never modifies any configuration.

Run it detached and control it with `--status` / `--stop`; `--stop`
lets every sampler finish the call it is in the middle of.

See USAGE.md for the full option list and the output layout.
