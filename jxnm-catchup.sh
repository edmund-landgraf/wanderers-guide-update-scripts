#!/usr/bin/env bash
# Operator-run catch-up for a Wanderer's Guide checkout that is far behind
# origin/main (issue #1, vps-jxnm / amba). Does not SSH anywhere.
#
# Default is dry-run. Mutating steps need --execute.
#   ./jxnm-catchup.sh preflight --src ~/wanderers-guide
#   ./jxnm-catchup.sh scan --src ~/wanderers-guide
#   ./jxnm-catchup.sh backup --src ~/wanderers-guide --execute
#   ./jxnm-catchup.sh upgrade --src ~/wanderers-guide --execute --yes
#   ./jxnm-catchup.sh verify --src ~/wanderers-guide
#   ./jxnm-catchup.sh rollback --from ~/logs/wg-update/catchup/<id> --execute
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=wg-update-common.sh
source "$HERE/wg-update-common.sh"

CMD=""
SRC="${WG_SRC:-}"
EXECUTE=0
YES=0
FETCH=0
PATCHES=0
ALLOW_HOST=0
FROM_DIR=""
BACKUP_ID=""

# First docker-compose commit and first supabase migration on public main
# (wanderers-guide/wanderers-guide). Used only as era hints.
DOCKER_ERA_SHA="373c15ff9d94c551bf4d6ec8b43dce19c1dddeb8"
FIRST_MIGRATION_SHA="91202737fe42117e212ec016a841c7d06d336b04"

usage() {
  cat <<'EOF'
Usage: jxnm-catchup.sh <command> [options]

Commands:
  preflight   Read-only checks (git, compose, dirty files, era, behind-count)
  scan        List migrations / compose / env / dump commits in HEAD..origin/main
  backup      Copy .env, overlays, skip-worktree files; pg_dump public+auth
  upgrade     Seed history, ff-only via update-wg-non-content, then content reload
  verify      Health probes after upgrade
  rollback    Restore git SHA, .env/overlays, public schema, previous frontend tag

Options:
  --src PATH          Wanderer's Guide compose checkout (not this repo)
  --execute           Actually change disk/docker (default: print plan)
  --yes / -y          Skip interactive pauses in the existing update scripts
  --fetch             git fetch origin (preflight/scan; off by default)
  --patches           After a successful upgrade, run apply-wg-patches.sh
  --allow-host        Permit --execute when hostname is not jxnm (e.g. vps-ahhh)
  --from DIR          Backup directory for rollback
  --backup-id ID      Reuse an existing catchup backup id on upgrade

Never runs docker compose up without a service name.
Never calls data/create-db-docker.sh.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    preflight|scan|backup|upgrade|verify|rollback)
      [[ -z "$CMD" ]] || { echo "Duplicate command" >&2; exit 2; }
      CMD="$1"; shift ;;
    --src)
      [[ $# -ge 2 && -n "$2" ]] || { echo "--src requires a path" >&2; exit 2; }
      SRC="$2"; shift 2 ;;
    --execute) EXECUTE=1; shift ;;
    --yes|-y) YES=1; shift ;;
    --fetch) FETCH=1; shift ;;
    --patches) PATCHES=1; shift ;;
    --allow-host) ALLOW_HOST=1; shift ;;
    --from)
      [[ $# -ge 2 && -n "$2" ]] || { echo "--from requires a directory" >&2; exit 2; }
      FROM_DIR="$2"; shift 2 ;;
    --backup-id)
      [[ $# -ge 2 && -n "$2" ]] || { echo "--backup-id requires an id" >&2; exit 2; }
      BACKUP_ID="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown arg: $1" >&2; usage; exit 2 ;;
  esac
done

[[ -n "$CMD" ]] || { usage; exit 2; }

dry() {
  if [[ "$EXECUTE" == "1" ]]; then
    "$@"
  else
    printf '[dry-run]'; printf ' %q' "$@"; printf '\n'
  fi
}

host_ok_for_execute() {
  local hn
  hn="$(hostname)"
  if [[ "$EXECUTE" != "1" ]]; then
    return 0
  fi
  if [[ "$CMD" == "preflight" || "$CMD" == "scan" || "$CMD" == "verify" ]]; then
    return 0
  fi
  case "$hn" in
    *jxnm*|*ahhh*) return 0 ;;
  esac
  if [[ "$ALLOW_HOST" == "1" ]]; then
    echo "hostname=$hn allowed via --allow-host"
    return 0
  fi
  echo "Refusing --execute on hostname '$hn' (not jxnm/ahhh). Pass --allow-host after review." >&2
  echo "Live amba WG was moved to vps-ahhh (issue #1 comment 2026-12-26)." >&2
  return 1
}

catchup_dir() {
  printf '%s\n' "$(init_log_dir)/catchup"
}

ensure_src() {
  if [[ -z "$SRC" ]]; then
    SRC="$(default_wg_src)"
  fi
  SRC="$(resolve_wg_src "$SRC")"
  assert_git_src "$SRC"
}

maybe_fetch() {
  if [[ "$FETCH" == "1" ]]; then
    git_c "$SRC" fetch origin
  fi
}

origin_main_sha() {
  git_c "$SRC" rev-parse origin/main 2>/dev/null || true
}

has_ancestor() {
  local src="$1" commit="$2" head="$3"
  git_c "$src" cat-file -e "${commit}^{commit}" 2>/dev/null || return 1
  git_c "$src" merge-base --is-ancestor "$commit" "$head" 2>/dev/null
}

classify_era() {
  local src="$1" head docker_ok=0 mig_ok=0
  head="$(head_sha "$src")"
  if has_ancestor "$src" "$DOCKER_ERA_SHA" "$head"; then
    docker_ok=1
  elif ! git_c "$src" cat-file -e "${DOCKER_ERA_SHA}^{commit}" 2>/dev/null && [[ -f "$src/docker-compose.yml" ]]; then
    docker_ok=1
  fi
  if has_ancestor "$src" "$FIRST_MIGRATION_SHA" "$head"; then
    mig_ok=1
  elif ! git_c "$src" cat-file -e "${FIRST_MIGRATION_SHA}^{commit}" 2>/dev/null; then
    if git_c "$src" ls-files -- 'supabase/migrations/*.sql' | grep -q .; then
      mig_ok=1
    fi
  fi
  if [[ "$docker_ok" != "1" ]]; then
    printf 'pre-docker\n'
  elif [[ "$mig_ok" != "1" ]]; then
    printf 'docker-pre-migrations\n'
  else
    printf 'docker-with-migrations\n'
  fi
}

cmd_preflight() {
  ensure_src
  require_cmd git
  require_cmd python3
  maybe_fetch
  local head origin behind era dirty remote
  head="$(head_sha "$SRC")"
  origin="$(origin_main_sha)"
  behind=""
  if [[ -n "$origin" ]]; then
    behind="$(git_c "$SRC" rev-list --count "${head}..origin/main" 2>/dev/null || true)"
  fi
  era="$(classify_era "$SRC")"
  remote="$(git_c "$SRC" remote get-url origin | sed -E 's#//[^/@]+@#//#')"
  dirty="$(worktree_real_dirty "$SRC" "$(init_log_dir)/debug-catchup-preflight.log" || true)"
  printf '=== preflight ===\n'
  printf 'host:            %s\n' "$(hostname)"
  printf 'src:             %s\n' "$SRC"
  printf 'origin:          %s\n' "$remote"
  printf 'HEAD:            %s (%s)\n' "$head" "$(head_date "$SRC")"
  printf 'origin/main:     %s\n' "${origin:-missing (fetch or --fetch)}"
  printf 'commits behind:  %s\n' "${behind:-unknown}"
  printf 'era:             %s\n' "$era"
  printf 'compose file:    %s\n' "$( [[ -f "$SRC/docker-compose.yml" ]] && echo yes || echo NO )"
  printf 'override.yml:    %s\n' "$( [[ -f "$SRC/docker-compose.override.yml" ]] && echo present || echo absent )"
  printf 'scripts repo:    %s\n' "$HERE"
  printf 'db container:    %s\n' "${WG_DB_CONTAINER:-wanderers-guide-db-1}"
  if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "${WG_DB_CONTAINER:-wanderers-guide-db-1}"; then
    printf 'db running:      yes\n'
  else
    printf 'db running:      no (or docker not talking to this host)\n'
  fi
  if [[ -n "$dirty" ]]; then
    printf 'dirty (blocked): yes\n%s\n' "$dirty"
  else
    printf 'dirty (blocked): no (.env / override / CRLF-only ignored)\n'
  fi
  printf '\nIssue #1: 2616 behind on 2026-12-26 maps to ~c76c24ac (2023-11-09) on current public main.\n'
  printf 'If behind is ~2616, era must be pre-docker — do not fast-forward.\n'
  printf 'Comment on #1: live amba WG is on vps-ahhh; jxnm checkout was removed.\n'
  if [[ "$era" == "pre-docker" ]]; then
    printf '\nRESULT: STOP. New Docker install + dump import, not update-wg-*.sh.\n'
    return 2
  fi
  if [[ -n "$behind" && "$behind" -gt 2000 ]]; then
    printf '\nRESULT: STOP. Behind-count %s is not a safe ff-only catch-up.\n' "$behind"
    return 2
  fi
  printf '\nRESULT: docker-era catch-up is allowed after backup + review of scan.\n'
  return 0
}

cmd_scan() {
  ensure_src
  maybe_fetch
  local head origin
  head="$(head_sha "$SRC")"
  origin="$(origin_main_sha)"
  [[ -n "$origin" ]] || { echo "origin/main missing. Pass --fetch on the WG host." >&2; return 1; }
  printf '=== scan %s..origin/main ===\n' "$(short_sha "$head")"
  printf '\n-- supabase/migrations added or modified --\n'
  git_c "$SRC" diff --name-status "$head" origin/main -- 'supabase/migrations/*.sql' || true
  printf '\n-- docker-compose / .env examples --\n'
  git_c "$SRC" diff --name-status "$head" origin/main -- docker-compose.yml '**/.env*' docs/docker.md docker/ || true
  printf '\n-- data dump commits --\n'
  git_c "$SRC" log --oneline "$head"..origin/main -- data/schema.sql data/data.sql | head -n 40
  printf '(truncated to 40)\n'
  printf '\n-- subjects matching Patreon, JWT, breaking, compose, migration --\n'
  git_c "$SRC" log --oneline "$head"..origin/main --grep='Patreon\|BREAKING\|docker-compose\|JWT\|GoTrue\|migration' -i | head -n 60
  printf '\nSee docs/jxnm-catchup-plan.md for the reviewed public-main attention list.\n'
}

backup_root_for() {
  local id="$1"
  printf '%s/%s\n' "$(catchup_dir)" "$id"
}

write_manifest() {
  local dir="$1"
  python3 - "$dir" <<'PY'
import json, os, sys, datetime
d = sys.argv[1]
man = os.path.join(d, "manifest.json")
row = {
    "ts": datetime.datetime.utcnow().strftime("%Y-%m-%dT%H:%M:%SZ"),
    "host": os.uname().nodename if hasattr(os, "uname") else "",
    "src": open(os.path.join(d, "src.path"), encoding="utf-8").read().strip() if os.path.isfile(os.path.join(d, "src.path")) else "",
}
if os.path.isfile(os.path.join(d, "old.sha")):
    row["oldSha"] = open(os.path.join(d, "old.sha"), encoding="utf-8").read().strip()
print(json.dumps(row, indent=2))
with open(man, "w", encoding="utf-8") as f:
    json.dump(row, f, indent=2)
    f.write("\n")
PY
}

cmd_backup() {
  ensure_src
  host_ok_for_execute
  local id dir
  id="${BACKUP_ID:-$(date -u +"%Y%m%dT%H%M%SZ")-$(short_sha "$(head_sha "$SRC")")}"
  dir="$(backup_root_for "$id")"
  printf 'backup id: %s\n' "$id"
  printf 'backup dir: %s\n' "$dir"
  dry mkdir -p "$dir/files" "$dir/overlay"
  if [[ "$EXECUTE" == "1" ]]; then
    mkdir -p "$dir/files" "$dir/overlay"
    printf '%s\n' "$SRC" >"$dir/src.path"
    head_sha "$SRC" >"$dir/old.sha"
    git_c "$SRC" rev-parse --abbrev-ref HEAD >"$dir/old.branch"
    git_c "$SRC" status --porcelain=v1 -uall >"$dir/git-status.porcelain" || true
    save_index_overlay "$SRC" "$dir/overlay" || true
    local f
    for f in .env docker-compose.override.yml; do
      if [[ -e "$SRC/$f" ]]; then
        cp -a "$SRC/$f" "$dir/files/$f"
      fi
    done
    write_manifest "$dir"
  else
    dry printf 'record HEAD, .env, override, skip-worktree overlay, pg_dump\n'
  fi

  local container="${WG_DB_CONTAINER:-wanderers-guide-db-1}"
  local dump="$dir/postgres-public-auth.dump"
  if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$container"; then
    if [[ "$EXECUTE" == "1" ]]; then
      local remote="/tmp/wg-catchup.dump"
      docker exec "$container" pg_dump -U "${DB_USER:-postgres}" -Fc -d "${LIVE_DB:-postgres}" -n public -n auth -f "$remote"
      docker cp "$container:$remote" "$dump"
      docker exec "$container" rm -f "$remote"
      printf 'dump bytes: %s\n' "$(wc -c <"$dump" | tr -d ' ')"
    else
      dry docker exec "$container" pg_dump -U postgres -Fc -d postgres -n public -n auth
    fi
  else
    printf 'WARN: db container %s not running; skipped pg_dump\n' "$container"
  fi
  printf '%s\n' "$dir"
}

seed_content_history() {
  local src="$1" old_sha="$2"
  local hist
  hist="$(last_successful_history content || true)"
  if [[ -n "$hist" ]]; then
    printf 'content history already present; not seeding\n'
    return 0
  fi
  local ts host
  ts="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
  host="$(hostname)"
  local json
  json="$(build_history_json "$ts" "$host" content "catchup-seed" "" "$old_sha" "$old_sha" "$old_sha" applied "seeded so pending migrations are HEAD-oldSha, not skip-all" "" "[]" '{"attempted":false,"ok":null,"detail":"seed"}')"
  if [[ "$EXECUTE" == "1" ]]; then
    append_history "$json"
    printf 'seeded content history newSha=%s\n' "$old_sha"
  else
    printf '[dry-run] seed history.jsonl with newSha=%s (prevents skip-all migrations)\n' "$old_sha"
  fi
}

cmd_upgrade() {
  ensure_src
  host_ok_for_execute
  local era
  era="$(classify_era "$SRC")"
  if [[ "$era" == "pre-docker" ]]; then
    echo "era=pre-docker: refusing upgrade. See docs/jxnm-catchup-plan.md" >&2
    return 2
  fi
  local behind origin
  origin="$(origin_main_sha)"
  if [[ -n "$origin" ]]; then
    behind="$(git_c "$SRC" rev-list --count "$(head_sha "$SRC")..origin/main")"
    if [[ "$behind" -gt 2000 ]]; then
      echo "behind=$behind: refusing ff-only. This matches the 2616-commit / 2023-era failure mode." >&2
      return 2
    fi
  fi
  local dirty
  dirty="$(worktree_real_dirty "$SRC" "$(init_log_dir)/debug-catchup-upgrade.log" || true)"
  if [[ -n "$dirty" ]]; then
    echo "dirty work tree (only .env/override allowed):" >&2
    echo "$dirty" >&2
    return 1
  fi

  local old_sha dir
  old_sha="$(head_sha "$SRC")"
  if [[ -z "$BACKUP_ID" ]]; then
    BACKUP_ID="$(date -u +"%Y%m%dT%H%M%SZ")-$(short_sha "$old_sha")"
  fi
  dir="$(backup_root_for "$BACKUP_ID")"
  printf 'Using backup id %s\n' "$BACKUP_ID"
  if [[ "$EXECUTE" == "1" && ! -f "$dir/old.sha" ]]; then
    cmd_backup
  elif [[ "$EXECUTE" != "1" ]]; then
    printf '[dry-run] would backup to %s if missing\n' "$dir"
  fi

  seed_content_history "$SRC" "$old_sha"

  local yes_flag=()
  [[ "$YES" == "1" ]] && yes_flag=(--yes)

  printf '=== non-content (ff-only, pending migrations, frontend only) ===\n'
  if [[ "$EXECUTE" == "1" ]]; then
    "$HERE/update-wg-non-content.sh" --src "$SRC" "${yes_flag[@]}"
  else
    dry "$HERE/update-wg-non-content.sh" --src "$SRC" "${yes_flag[@]}"
  fi

  printf '=== official content reload (user rows kept) ===\n'
  if [[ "$EXECUTE" == "1" ]]; then
    "$HERE/update-wg-content.sh" --src "$SRC" "${yes_flag[@]}"
  else
    dry "$HERE/update-wg-content.sh" --src "$SRC" "${yes_flag[@]}"
  fi

  if [[ "$PATCHES" == "1" ]]; then
    printf '=== apply-wg-patches.sh (local deployed branch) ===\n'
    if [[ "$EXECUTE" == "1" ]]; then
      "$HERE/apply-wg-patches.sh" "$SRC"
    else
      dry "$HERE/apply-wg-patches.sh" "$SRC"
    fi
  fi

  printf 'Reminder: if functions was recreated without wgui-ext, restore that overlay on the WGUI host.\n'
  printf 'Do not docker compose up --build with no service name.\n'
}

cmd_verify() {
  ensure_src
  local container="${WG_DB_CONTAINER:-wanderers-guide-db-1}"
  printf '=== verify ===\n'
  printf 'HEAD %s behind origin/main: ' "$(short_sha "$(head_sha "$SRC")")"
  if git_c "$SRC" rev-parse origin/main >/dev/null 2>&1; then
    git_c "$SRC" rev-list --count "$(head_sha "$SRC")..origin/main"
  else
    printf 'unknown\n'
  fi
  if docker ps --format '{{.Names}} {{.Status}}' 2>/dev/null | grep -E 'wanderers-guide|wgui' || true; then
    :
  fi
  if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$container"; then
    docker exec -i "$container" psql -U "${DB_USER:-postgres}" -d "${LIVE_DB:-postgres}" -At -c \
      "SELECT 'official=' || COUNT(*) FILTER (WHERE user_id IS NULL) || ' user=' || COUNT(*) FILTER (WHERE user_id IS NOT NULL) FROM public.content_source;"
    docker exec -i "$container" psql -U "${DB_USER:-postgres}" -d "${LIVE_DB:-postgres}" -At -c \
      "SELECT 'characters=' || COUNT(*) FROM public.\"character\";"
  else
    printf 'db container not running on this machine\n'
  fi
  local hist
  hist="$(last_successful_history content || true)"
  printf 'last content history: %s\n' "${hist:-none}"
}

cmd_rollback() {
  host_ok_for_execute
  [[ -n "$FROM_DIR" ]] || { echo "--from DIR is required" >&2; exit 2; }
  [[ -d "$FROM_DIR" ]] || { echo "backup dir not found: $FROM_DIR" >&2; exit 1; }
  local old_sha src_path
  old_sha="$(cat "$FROM_DIR/old.sha")"
  src_path="$(cat "$FROM_DIR/src.path")"
  SRC="${SRC:-$src_path}"
  SRC="$(resolve_wg_src "$SRC")"
  printf 'rollback src=%s sha=%s\n' "$SRC" "$old_sha"
  if [[ "$EXECUTE" != "1" ]]; then
    dry git_rollback "$SRC" "$old_sha" "$(init_log_dir)/debug-catchup-rollback.log"
    dry printf 'restore files from %s/files and overlay\n' "$FROM_DIR"
    dry printf 'pg_restore --clean --if-exists -n public\n'
    dry frontend_rollback "$SRC" "$(init_log_dir)/debug-catchup-rollback.log" ""
    return 0
  fi
  local debug
  debug="$(init_log_dir)/debug-catchup-rollback.log"
  git_rollback "$SRC" "$old_sha" "$debug" || true
  restore_index_overlay "$SRC" "$FROM_DIR/overlay"
  local f
  for f in .env docker-compose.override.yml; do
    if [[ -f "$FROM_DIR/files/$f" ]]; then
      cp -a "$FROM_DIR/files/$f" "$SRC/$f"
    fi
  done
  local container="${WG_DB_CONTAINER:-wanderers-guide-db-1}"
  local dump="$FROM_DIR/postgres-public-auth.dump"
  if [[ -f "$dump" ]] && docker ps --format '{{.Names}}' | grep -qx "$container"; then
    local remote="/tmp/wg-catchup.dump"
    docker cp "$dump" "$container:$remote"
    docker exec -i "$container" psql -U "${DB_USER:-postgres}" -d "${LIVE_DB:-postgres}" -v ON_ERROR_STOP=1 -c \
      "DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;" || true
    docker exec "$container" pg_restore -U "${DB_USER:-postgres}" -d "${LIVE_DB:-postgres}" --clean --if-exists --no-owner --no-acl -n public "$remote" || true
    docker exec "$container" rm -f "$remote"
    WG_SRC="$SRC" WG_REPAIR_GRANTS_ONLY=1 WG_DEBUG_LOG="$debug" "$HERE/wg-reload-official-content.sh" || true
  else
    echo "WARN: skipped db restore (missing dump or container)" >&2
  fi
  if docker image inspect wg-frontend-prev:local >/dev/null 2>&1; then
    frontend_rollback "$SRC" "$debug" "" || true
  fi
  printf 'rollback finished; run verify\n'
}

case "$CMD" in
  preflight) cmd_preflight ;;
  scan) cmd_scan ;;
  backup) cmd_backup ;;
  upgrade) cmd_upgrade ;;
  verify) cmd_verify ;;
  rollback) cmd_rollback ;;
esac
