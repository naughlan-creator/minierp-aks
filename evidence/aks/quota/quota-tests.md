# Per-tenant ResourceQuota and LimitRange: tests

**Date:** 2026-12-15. Times are UTC; Helm shows local time (UTC+2).

**Result:** each tenant namespace now has a ResourceQuota (`tenant-quota`) and a LimitRange (`tenant-defaults`), rendered by the chart (decision 028). All three tests behaved as expected on **both** tenants. Every pod the chart creates declares its own resources, so the quota never depends on defaults. Hooks and scheduled backups run under the quota.

## Settings

| ResourceQuota `tenant-quota` | Hard |
|---|---|
| requests.cpu | 2 |
| requests.memory | 8Gi |
| limits.memory | 10Gi |
| pods (non-terminal) | 20 |
| persistentvolumeclaims | 4 |
| requests.storage | 64Gi |
| services.loadbalancers | 0 |
| services.nodeports | 0 |

LimitRange `tenant-defaults`, per container:
- default request `cpu 50m, memory 64Mi`
- default limit `memory 256Mi`
- max `memory 3Gi`

The quota is sized for the worst case of everything the chart runs at once: about 7Gi of requests and 9Gi of limits.

| Pod | Memory request / limit | CPU request |
|---|---|---|
| SQL | 3Gi / 3Gi | 250m |
| API ×3 (2 replicas + rollout surge) | 768Mi / 1.5Gi | 300m |
| restore-verify (scratch SQL + sqlcmd container) | 2624Mi / 2816Mi | 300m |
| migrate, period-end | 2 × 256Mi / 512Mi | 200m |
| pre-upgrade, full and log backups | 3 × 64Mi / 256Mi | 150m |

## Steady-state use (both tenants identical)

```
Resource                Used    Hard
limits.memory           4Gi     10Gi
persistentvolumeclaims  2       4
pods                    3       20
requests.cpu            450m    2
requests.memory         3584Mi  8Gi
requests.storage        26Gi    64Gi
services.loadbalancers  0       0
services.nodeports      0       0
```

That's SQL (3Gi) plus two API pods (2 × 256Mi). Storage is the 16Gi SQL disk plus the 10Gi documents share.

## Test 1: a runaway scale-up stops at the quota

`kubectl scale deployment api --replicas=30` on tenant-a:

```
NAME             DESIRED   CURRENT   READY
api-9d754f5c4    30        14        8
```
```
Warning FailedCreate replicaset/api-9d754f5c4 Error creating: pods "api-9d754f5c4-m54zp" is forbidden:
  exceeded quota: tenant-quota, requested: limits.memory=512Mi, used: limits.memory=10Gi, limited: limits.memory=10Gi
```

- **The ReplicaSet stopped at 14 pods.** Admission refused the rest.
- **The limits budget ran out first:** 4Gi used + 12 × 512Mi = 10Gi. Each API pod costs 512Mi in limits but only 256Mi in requests, and the limits budget is only 1.25× the requests budget.
- **Only 8 of the 14 pods became Ready.** The rest were Pending because the shared tenants nodes had no room left. That's the failure the quota exists to cap: without it, all 30 would have been created and would have competed with the other tenant's pods for the pool.
- Scaled back to 2. Same result on tenant-b.

## Test 2: a container that declares nothing gets the defaults

`kubectl run lr-default --image=…minierp:<tag> --restart=Never --command -- sleep 30`:

```
{"limits":{"memory":"256Mi"},"requests":{"cpu":"50m","memory":"64Mi"}}
```

## Test 3: an oversized container is refused

A pod with a 4Gi memory request and limit:

```
Error from server (Forbidden): error when creating "STDIN": pods "lr-too-big" is forbidden:
  maximum memory usage per Container is 3Gi, but limit is 4Gi
```

## Hooks and scheduled Jobs under the quota

**First upgrade:** the hooks ran **before** the quota existed. Pre-upgrade hooks run before Helm applies the release's normal resources, so the new LimitRange and quota didn't exist yet. The render check also showed that `migrate-job.yaml` had no `resources:` block. Its pod from that upgrade had `resources: {}`. On the next upgrade it would have quietly received the LimitRange defaults (64Mi/256Mi) instead of a size we chose.

**Fix, then a second upgrade on each tenant (the first one under the quota):** tenant-a revision 12, tenant-b revision 17. Both hook pods now carry explicit resources:

| Hook pod | Resources |
|---|---|
| `migrate` | `{"limits":{"memory":"512Mi"},"requests":{"cpu":"100m","memory":"256Mi"}}` (from `api.resources`) |
| `sql-backup-pre-upgrade` | `{"limits":{"memory":"256Mi"},"requests":{"cpu":"50m","memory":"64Mi"}}` (from `backup.resources`) |

The scheduled log backups after the change ran under the quota with their own 64Mi request, and succeeded:

```
sql-backup-log-29955705  Succeeded  13:45:00Z  64Mi    (tenant-a and tenant-b)
sql-backup-log-29955720  Succeeded  14:00:00Z  64Mi    (tenant-a and tenant-b)
```

**Restore-verify under the quota:** a run started by hand (`kubectl create job rv-quota-check --from=cronjob/sql-restore-verify` on tenant-b) ran 14:01:43–14:03:12Z next to SQL and the two API pods, and passed: `DBCC CHECKDB … found 0 errors`, `Invariants OK`, `RESTORE-VERIFY OK (total 14s)`. The largest pod in the namespace (2624Mi requested) fits in the quota with the rest of the tenant running.

## Findings

1. **A memory quota refuses pods without memory requests.** Before this change, the backup CronJobs, `migrate`, `period-end` and the pre-upgrade hook declared no resources. A quota without a LimitRange would have let the backup Jobs be created and then refused their pods, so backups would have stopped silently until the backup alert fired. The next upgrade would have failed at its first hook. Every pod in the chart now declares its own resources, and the LimitRange is only the safety net.
2. **Chart changes that hooks depend on take effect one upgrade later.** Hooks run before Helm applies the release's normal resources. The first upgrade that adds a LimitRange or quota doesn't test the hooks under it. Only the second does.
3. **For the API, the limits budget binds before the requests budget.** Its limit is twice its request, and the limits budget is only 1.25× the requests budget. For the chart's real mix of pods, the worst case is 9Gi of limits against 10Gi.
4. **The quota bounds what a tenant can reserve, not what it uses.** Actual memory use is capped by each container's limit. CPU has no limits by design, so a busy tenant can use spare CPU. Stronger noisy-neighbour isolation needs a dedicated node pool.
