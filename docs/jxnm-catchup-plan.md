# vps-jxnm Wanderer's Guide catch-up plan

Operator-run plan for [issue #1](https://github.com/edmund-landgraf/wanderers-guide-update-scripts/issues/1).
This repository only ships **plan + scripts**. Nothing here SSHes to a host.
Edmund reviews, copies the scripts onto the WG host, and runs them himself.

**Do not** `git pull` a 2,000+ commit gap on a live database.

## What the issue recorded

| Fact | Source |
| --- | --- |
| On 2026-12-26, `~/wanderers-guide` on **vps-jxnm** tracked `https://github.com/wanderers-guide/wanderers-guide.git` and was **2,616 commits behind** `origin/main`. | issue body |
| There was **no** `~/wg-update-scripts` clone on jxnm (unlike **vps-ahhh**). | issue body |
| Comment on 2026-12-26: stale `~/wanderers-guide` was **removed** on jxnm; live amba WG runs on **vps-ahhh**; `WG_REPO` was dropped from jxnm AMBA `.env`. | issue comment |

Treat jxnm as **not the live amba stack today**. If a lagging checkout is restored on jxnm, or the same lag exists on ahhh, use this plan. Do not assume the 2,616 figure is still current; `jxnm-catchup.sh preflight` prints the live behind-count.

## Same workflow as vps-ahhh?

**Yes, once the checkout is docker-era and on `main` with a compose file** — install `~/wg-update-scripts`, point `--src` at the compose checkout, and use `update-wg-content.sh` / `update-wg-non-content.sh`. Do **not** start with those scripts alone on a 2,616-commit gap: they refuse a dirty tree, fast-forward `origin/main` in one step, and if **no content history** exists on the host they **mark every current `supabase/migrations/*.sql` as already applied and skip them**.

That ledger behaviour is correct for ahhh after a successful content swap. It is **wrong** for a first catch-up. `jxnm-catchup.sh upgrade` seeds `history.jsonl` with the **pre-upgrade SHA** first so pending migrations are the files added in the gap.

### Host notes (amba / WGUI)

| Topic | Rule |
| --- | --- |
| Scripts clone | `~/wg-update-scripts` (this repo) |
| WG compose checkout | `--src ~/wanderers-guide` (not this repo) |
| Experimental nav | `docker/experimental-nav.compose.yml` → optional `docker-compose.override.yml`; non-content rebuilds still pass `-f` |
| WGUI edge overlay | **Never** `docker compose up -d --build` with no service name. That recreates `functions` from WG compose alone and drops `wgui-ext`. If that happens: `cd ~/node-sites/WandersGuideUI && WG_DIR="$HOME/wanderers-guide" npm run stack:restart` (path as on ahhh) |
| `.env` / skip-worktree OAuth | Existing helpers keep these; catch-up also copies them into a dated backup dir |
| Patches | `apply-wg-patches.sh` rebuilds local `deployed` = `origin/main` + `patches/*`. Re-run **after** the fast-forward if this host uses `deployed` |

## Public upstream snapshot (no server access)

Analyzed **wanderers-guide/wanderers-guide** `origin/main` at **e5fcc053** (`2026-12-29`, `[no ci] Update Schema`). That tip has **2,632** commits.

`git rev-list --count HEAD..origin/main == 2616` on that tip means HEAD is **c76c24ac** (`2023-11-09`, "Polished content linking") — **sixteen commits after init**, years before Docker, Starfinder, or `supabase/migrations/`.

If preflight reports ~2,616 behind, this is **not** a content/migration catch-up. It is a **new Docker stack + data import**. Stop and do not fast-forward onto the live volume.

| Behind-count (approx.) | Likely HEAD era | Action |
| --- | --- | --- |
| ~2,616 | Nov 2023, pre-docker | **Abort.** New install; restore users from dump; do not `merge --ff-only` onto the old tree. |
| ~569 | `373c15ff` 2026-05-03 `feat: added docker setup` | Docker-era. Seed history, backup, then schema migrations + content swap + frontend-only rebuild. |
| smaller | after 2026-06-25 | Same scripts; gap is mostly official dumps + targeted SQL. |

Preflight classifies using the first docker-compose commit **373c15ff** and the first migration commit **91202737** (2026-06-25).

## Breaking / attention items in the docker-era gap

Schema files live in `supabase/migrations/` (none existed before 2026-06-25). Content dumps (`data/schema.sql`, `data/data.sql`) have hundreds of `[no ci] Update Schema` commits; those are catalog refreshes, not app deploys.

### Must apply (schema / security / platform)

| Migration / change | Why it matters |
| --- | --- |
| `20260625000000_character_updated_at.sql` | Optimistic concurrency on `character.updated_at`. Safe before the new frontend; required once it is rebuilt. |
| `20260717000000_public_user_secret_columns.sql` | Revokes REST access to api/patreon secrets on `public_user`. |
| `20260717000001_campaign_join_key.sql` | Stops `join_key` leaking to every authenticated user. |
| `20260718120000_campaign_membership_guard.sql` | New `campaign_join_grant` + trigger so campaign attach is not client-trust. |
| `20260718000000_content_updated_at.sql` | Per-source content cache tokens. |
| `20260729000000_noop_guard_generated_columns.sql` | Restores no-op guard broken by generated `search_tsv`. |
| `20260827000000_content_meta_data_jsonb.sql` | `meta_data` jsonb + index. |
| `20260905000000_edge_work_budget.sql` | New `edge_work_budget` table + RLS; AI/vector admission. |
| `20260905010000_account_moderation_writes.sql` | Policy/revoke for moderation writes. |
| `20260928010000_hazard_type.sql` | New column on catalog tables. |
| `20261117000000_patreon_creator_verification.sql` | New `wg_patreon_private` schema, vault secrets, RLS. Needs **pg vault** / extension available on the DB image. |
| `20261117010000_patreon_creator_scheduler.sql` | DB scheduler for Patreon reconciliation. |
| Compose `functions` env | `CONTENT_UPDATE_KEY`, `PATREON_V2_CLIENT_ID`, `PATREON_V2_CLIENT_SECRET`, `PATREON_CREATOR_ENABLED`, `PATREON_SYNC_SECRET_SHA256`, `PATREON_SCHEDULER_KEY`. Missing keys disable or break linking; they do not by themselves migrate data. |
| `25aa805b` / `3ed99891` / `dfffc164` | Patreon **API v2**. Old v1 client config will not link. |
| `ad1f575d` | `CONTENT_UPDATE_KEY` in header **or** legacy body; unset key must not compare equal. |
| `13abd5c3` | Edge functions must strip generated `search_tsv` on write. |
| `881dc17a` | Self-hosted edge CPU limits raised; old runtime may OOM on large fetches. |
| Kong / GoTrue / PostgREST image pins in current `docker-compose.yml` | Recreating **all** services is out of scope for `update-wg-non-content.sh` (frontend only). Plan a **separate** reviewed recreate if auth/kong/db images must move. |
| `data/create-db-docker.sh` | **Forbidden** on an existing install. Drops/replaces `public`. |

### Catalog SQL (idempotent-ish data fixes)

Dozens of `202609*`–`202611*` files repair War of Immortals, Treasure Vault, Tech Core, shared ancestries, Curator, etc. Content reload already replays every `supabase/migrations/*.sql` after the official-row swap. Catch-up still applies **pending** files **before** swap so schema exists for the new dumps.

### Frontend / functions

A 2,616-commit (or even 569-commit) jump rebuilds a different Vite app. Confirm `PUBLIC_SUPABASE_URL` and `ANON_KEY` in `.env` **before** rebuild; those are baked into the image.

## Recommended order (docker-era only)

1. **Install** this repo on the WG host as `~/wg-update-scripts` (git clone, `chmod +x *.sh`).
2. **Preflight** (read-only): `./jxnm-catchup.sh preflight --src ~/wanderers-guide`
3. Read the printed **era** (`pre-docker` → stop).
4. **Backup** (writes only under the log/backup dir): `./jxnm-catchup.sh backup --src ~/wanderers-guide --execute`
5. Review `scan` output (migrations, compose, env keys, dump commits).
6. **Upgrade** (explicit): `./jxnm-catchup.sh upgrade --src ~/wanderers-guide --execute --yes`
   - Seeds content history with the old SHA if missing
   - Fast-forwards with the existing non-content helper (migrations + **frontend only**)
   - Reloads official catalog with the existing content helper (pg_dump first; user rows stay)
   - Re-applies patch sets onto `deployed` only if `--patches` is passed
7. **Verify**
8. If failed before a committed catalog swap: **rollback** from the backup directory
9. If `functions` was recreated without WGUI: restore the overlay (command above)
10. Only after ahhh/jxnm is healthy: optional cron from the root README (content 03:15, non-content 03:45)

## Rollback scope

| Layer | What rollback restores | What it does not |
| --- | --- | --- |
| Git | `reset --hard` to pre-upgrade SHA; restores skip-worktree / `.env` | Untracked files except those copied in the backup dir |
| Database | `pg_restore --clean --if-exists -n public` plus grant repair | Full `auth` ACL-preserving restore (dump includes auth for emergency only; see `wg-reload-official-content.sh`) |
| Frontend | Retag `wg-frontend-prev:local` if the upgrade tagged it | Other compose services |
| Catalog swap | If swap already committed, scripts **will not** git-reset the dump SHA and **will not** auto-restore the catalog | Manual restore from the dated `.dump` |

## Dry-run

Every mutating subcommand without `--execute` prints the commands and exits 0.
`preflight` and `scan` never mutate (except `git fetch` when the src is a real checkout **and** `--fetch` is passed; default is no fetch so a review laptop can scan a clone).
