# Rollback rehearsal 1: bad app image (crash loop) on tenant-b

**Date:** 2026-12-15. Times are UTC unless marked local (UTC+2, as shown by Helm and the probe).

**Result:** the bad release never served traffic. `helm rollback` restored service with **0 failed requests**, and the data matched the baseline exactly.

## Setup

| Item | Value |
|---|---|
| Starting release | revision 7: app v2, image `c4b4dd0ec495c7a95f29df5bdd6fb8bd7b034f52` (added a nullable `CustomerReference` column) |
| Bad release | image `minierp:rehearsal-crash`, built with `az acr build` from `scripts/rehearsals/crash.Dockerfile` on top of the v2 image. It exits 1 at startup in `web` mode. `migrate` still works, so the upgrade passes both hooks and fails only at rollout, like a real bad build. |
| Rollout settings | `maxUnavailable: 0`, `maxSurge: 1`, 2 replicas (one per zone), PDB `minAvailable: 1` |
| User-side probe | `GET /stock` every 2 s through a port-forward, for the whole rehearsal |

## What happened

| Time | Event |
|---|---|
| 07:29:03 | `helm upgrade --set image.tag=rehearsal-crash`: revision 8 |
| 07:29:10–07:29:16 | Pre-upgrade hook: COPY_ONLY backup `pre-upgrade/MiniErp_r8_20261215T072911Z.bak`, verified |
| 07:29:17–07:29:23 | Migrate hook (bad image, `migrate` mode): no pending migrations, success |
| ~07:29:41 | Helm returns after 38 s and records revision 8 as **`deployed` / `Upgrade complete`** |
| | One new pod `api-6bbb65667-nggqb` in `CrashLoopBackOff` (5 restarts within 3.5 min). The two v2 pods stay `Running` and Ready. |
| 235 s after the upgrade started | `kubectl rollout status --timeout 3m` fails: the failure is detected |
| 07:34:32 | `helm rollback minierp 7`: revision 9, `Rollback to 7` |
| 31 s later | `rollout status` succeeds. The crashing ReplicaSet is scaled to 0. |
| 09:37:12 local | Probe stopped: **ok=184 fail=0** |

Pods before the rollback:

```
NAME                  READY   STATUS             RESTARTS      AGE     NODE
api-558454bb7-jj82m   1/1     Running            0             90m     aks-tenants-40447402-vmss000007
api-558454bb7-tmbrn   1/1     Running            0             90m     aks-tenants-40447402-vmss000006
api-6bbb65667-nggqb   0/1     CrashLoopBackOff   5 (52s ago)   3m32s   aks-tenants-40447402-vmss000007
```

Pods after the rollback: the **same two pods**, 0 restarts. Nothing was restarted or rescheduled.

```
NAME                  READY   STATUS    RESTARTS   AGE   NODE
api-558454bb7-jj82m   1/1     Running   0          97m   aks-tenants-40447402-vmss000007
api-558454bb7-tmbrn   1/1     Running   0          97m   aks-tenants-40447402-vmss000006
```

Helm history:

```
REVISION  UPDATED                   STATUS      DESCRIPTION
7         Tue Dec 15 08:02:00 2026  superseded  Upgrade complete
8         Tue Dec 15 09:29:03 2026  superseded  Upgrade complete
9         Tue Dec 15 09:34:32 2026  deployed    Rollback to 7
```

ReplicaSets after the rollback. The v2 ReplicaSet was reused, and its Deployment revision went from 4 to 6:

```
RS              DESIRED  READY  IMAGE                    REV
api-558454bb7   2        2      minierp:c4b4dd0…         6
api-6bbb65667   0        -      minierp:rehearsal-crash  5
```

Verify after the rollback, against `evidence/aks/tenant-b/baseline-v2.json`: **MATCHES**.

## Timings

| Measure | Value |
|---|---|
| `helm upgrade` (both hooks included) | 38 s |
| Detection (`rollout status` timeout) | 235 s after the upgrade started. This is set by the 3-minute timeout chosen. The crash itself was visible within seconds. |
| `helm rollback` until the rollout was healthy | 31 s |
| Failed user requests | 0 of 184 |
| Data lost | none (no schema or data change, verify MATCHES) |

## Findings

1. **Helm reports a broken release as successful.** Without `--wait` (decision 012: API readiness depends on the schema, so `--wait` and the migrate hook don't mix), Helm only confirms that the API server accepted the manifests. Revision 8 was `deployed` / `Upgrade complete` while its only new pod was crash-looping. **Every upgrade must be followed by `kubectl rollout status`.** The rollback runbook makes it a required step.
2. **`maxUnavailable: 0` turns a bad build into a stalled rollout, not an outage.** The new pod never became Ready, so it never joined the Service, and Kubernetes never removed an old pod. Users stayed on v2 throughout.
3. **The rollback needed no new pods.** Revision 7's pod template matched the existing v2 ReplicaSet, so the Deployment scaled the bad ReplicaSet to 0 and adopted the old one again. This needs `revisionHistoryLimit` to keep old ReplicaSets (default 10).
4. **No hooks run on `helm rollback`.** Our hooks are `pre-upgrade` and `post-install` only, so the rollback took no backup and ran no migration. That's correct here, because the schema stayed at v2 and the rollback image was v2. That condition is what makes this an "easy" rollback. Rehearsal 2 covers the case where the schema is the problem.
5. **The pre-upgrade backup ran even though it wasn't needed.** r8 cost 6 s, and the backup is the safety net for a failed migration.

## Clean-up

The `minierp:rehearsal-crash` tag is deleted from ACR after this evidence is written (see the rollback runbook). The scaled-to-0 ReplicaSet `api-6bbb65667` ages out of `revisionHistoryLimit`.
