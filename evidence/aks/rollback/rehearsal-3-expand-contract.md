# Rollback rehearsal 3: a schema change that breaks behaviour, and expand/contract, on tenant-b

**Date:** 2026-12-15. Times are UTC; the probe and Helm show local time (UTC+2).

**Result:** the rename that broke v2 in rehearsal 2 was shipped again as the **expand** half of an expand/contract change. Then tenant-b went v2 → v3 → **rollback to v2** → v3, with **0 application errors** and **no restore**. Data written by each version was readable by the other.

## The problem being solved

A migration can succeed and still break behaviour: an in-place `sp_rename` of `SalesOrders.CustomerReference` works for v3, but the previous release still queries the old name. Rehearsal 2 showed what that means (`rehearsal-2-halfway-migration.md`, finding 2):
- v2 running against the renamed column returned **500s while staying Ready**, for 6 minutes.
- `helm rollback` doesn't change the schema, so the only way back to v2 was a **restore**. That loses every write since the upgrade.

So after an in-place rename has been running for a day, "roll back" really means "restore, and lose a day of orders".

## The expand/contract plan

| Release | Schema | Code | Safe rollback target |
|---|---|---|---|
| v2 `c4b4dd0…` | `CustomerReference` | reads and writes the old column | — |
| **v3, expand** (`main`, CI-built) | migration `ExpandCustomerPoNumber`: adds nullable `CustomerPoNumber`, then an idempotent backfill `UPDATE … SET CustomerPoNumber = CustomerReference WHERE CustomerPoNumber IS NULL AND CustomerReference IS NOT NULL` | **writes both** columns; reads `CustomerPoNumber ?? CustomerReference`; the API accepts both field names and returns both | **v2** |
| v4, contract (later) | backfill again, then drop `CustomerReference` | new column only | v3 only |

v3 also fixes the null-SKU bug found during rehearsal 2's set-up: a line without `sku` now returns 400 instead of an unhandled `NullReferenceException` (500).

## What happened

| Local (UTC+2) | Revision | Step | Result |
|---|---|---|---|
| | 11 | Start: v2 | baseline `baseline-pre-v3.json` |
| 13:10:19 | 12 | `helm upgrade` → v3: pre-upgrade backup r12, then the expand migration | Both existing PO rows backfilled (below). Order **SO000250** created on v3 with the new field `customerPoNumber = PO-V3-0001`. |
| 13:14:07 | 13 | `helm rollback minierp 11` → **v2** ("v3 misbehaves") | v2 reads SO000250: `customerReference : PO-V3-0001`, thanks to the dual write. Order **SO000251** created on v2 with `customerReference = PO-V2-0001`. |
| 13:15:19 | 14 | `helm upgrade` → v3 again: backup r14 (11:15:30–11:15:36 UTC), migrate 11:15:38–11:15:43 UTC, `Migrations complete`, nothing to apply | v3 reads SO000251: `customerPoNumber : PO-V2-0001`, thanks to the fallback read |
| 13:17:34 | 14 | Probe stopped | **ok=177 http-fail=0 conn-fail=4** |

The probe (`GET /orders/SO000200` every 2 s) ran through all three changes. The 4 `conn-fail`s are the port-forward reconnecting when its pod was replaced: no HTTP response was received. **No request got an error response from the application.**

After the first upgrade (v3), the backfill copied the existing values:

```
OrderNumber CustomerReference CustomerPoNumber
SO000199    PO-2026-0042      PO-2026-0042
SO000200    PO-2026-0042      PO-2026-0042
```

After v3 → v2 → v3:

```
OrderNumber CustomerReference CustomerPoNumber
SO000199    PO-2026-0042      PO-2026-0042
SO000200    PO-2026-0042      PO-2026-0042
SO000250    PO-V3-0001        PO-V3-0001       <- written by v3: both columns
SO000251    PO-V2-0001        NULL             <- written by v2 during the rollback: old column only
```

`GET /orders/SO000250` on **v2**:

```
orderNumber       : SO000250
customerReference : PO-V3-0001
```

`GET /orders/SO000251` on **v3**:

```
orderNumber       : SO000251
customerPoNumber  : PO-V2-0001
customerReference : PO-V2-0001
```

Helm history:

```
11  superseded  Rollback to 9
12  superseded  Upgrade complete
13  superseded  Rollback to 11
14  deployed    Upgrade complete
```

Verify at the end (`baseline-v3.json`): `ok=True`, no invariant violations. There are 202 orders, two more than before the rehearsal (SO000250 and SO000251), so the fingerprint changes as expected.

## Findings

1. **After the expand step, a rollback is a non-event.** v3 → v2 → v3 needed only `helm rollback` and `helm upgrade`: no restore and no data loss, with zero application errors. Compare rehearsal 2: 6 minutes of 500s and a restore for the same rename done in place.
2. **Dual write keeps the old version working. The fallback read keeps the new version working.** Each covers a different direction: v2 could read v3's order because v3 also wrote the old column, and v3 could read v2's order because it falls back to the old column.
3. **Rows written during a rollback leave a gap that the migration doesn't fix.** SO000251 has `CustomerPoNumber = NULL` in the database. Re-upgrading didn't re-run the backfill, because EF applies each migration once. The fallback read hides the gap today, so the **contract release must start with the same backfill** before it drops the old column.
4. **The contract release moves the rollback boundary.** Once `CustomerReference` is dropped, v2 *and* v3 break if deployed again, because v3 still writes the old column. The contract ships only when nobody will roll back past v3, for example after every tenant has run v3 for an agreed period. From then on, the rollback target is v3's schema with v4's code, not older.
5. **API clients are another "previous version".** The same idea applies at the API boundary: v3 accepts `customerReference` and `customerPoNumber`, and returns both, so v2-era clients keep working.

## Found along the way: the orphaned-documents check reports every file

Verify printed `Documents orphans (107)` with `ok=True`. Every saved report since the first one has the same pattern:
- tenant-b: 107 orphans, which is every invoice file
- tenant-a: 105–106 orphans

The orphan query in `VerifyEndpoints.cs` lists **every file** under the tenant's documents root. It never excludes the files the database references. So the "orphans" check has never worked; only `missing` and `hashMismatch` were real. It didn't affect `ok` or the fingerprint, so none of the earlier drill results change. The fix is to exclude paths found in `expected`. It goes in a follow-up app release.
