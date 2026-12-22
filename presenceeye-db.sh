#!/usr/bin/env bash
#
# PresenceEye MongoDB Backup & Restore Utility
# Requires: mongodump, mongorestore, gzip
#
# Configuration: .env in the same directory as this script.
# Keep .env private; it contains database credentials.

set -Eeuo pipefail
IFS=$'\n\t'
umask 077

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="$SCRIPT_DIR/.env"
BACKUP_ROOT="$SCRIPT_DIR/backups"

die() {
  printf '\nERROR: %s\n' "$*" >&2
  exit 1
}

pause() {
  printf '\nPress Enter to continue...'
  read -r _
}

load_config() {
  [[ -f "$ENV_FILE" ]] || die "Configuration file not found: $ENV_FILE"
  # .env must contain trusted, shell-compatible KEY=value assignments.
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a

  : "${MONGODB_URI:?MONGODB_URI is missing from .env}"
  : "${MONGODB_DATABASE:?MONGODB_DATABASE is missing from .env}"

  BACKUP_ROOT="${BACKUP_DIR:-$SCRIPT_DIR/backups}"

  # Optional second database: the materials service. Same cluster by default;
  # set MATERIALS_MONGODB_URI only if it lives elsewhere.
  MATERIALS_DATABASE="${MATERIALS_DATABASE:-}"
  MATERIALS_MONGODB_URI="${MATERIALS_MONGODB_URI:-$MONGODB_URI}"
}

check_dependencies() {
  local missing=()
  command -v mongodump >/dev/null 2>&1 || missing+=("mongodump")
  command -v mongorestore >/dev/null 2>&1 || missing+=("mongorestore")
  command -v gzip >/dev/null 2>&1 || missing+=("gzip")

  if ((${#missing[@]})); then
    printf 'Missing required tools: %s\n' "${missing[*]}"
    printf 'Install MongoDB Database Tools and gzip, then run this utility again.\n'
    return 1
  fi
}

ensure_private_config() {
  chmod 600 "$ENV_FILE" 2>/dev/null || true
}

timestamp() {
  date '+%Y%m%d_%H%M%S'
}

backup_database() {
  local db="$1" uri="$2"
  local stamp archive metadata temp_archive

  # mongodump refuses a database in both the URI and --db: drop the one in the URI.
  uri="$(printf '%s' "$uri" | sed -E 's#^([a-z+]+://[^/?]+)/[^?]*#\1/#')"

  stamp="$(timestamp)"
  mkdir -p "$BACKUP_ROOT"
  chmod 700 "$BACKUP_ROOT"

  archive="$BACKUP_ROOT/${db}_${stamp}.archive.gz"
  metadata="${archive}.meta"
  temp_archive="${archive}.tmp"

  printf '\nCreating backup\n'
  printf 'Database: %s\nDestination: %s\n\n' "$db" "$archive"

  if ! mongodump \
    --uri="$uri" \
    --db="$db" \
    --archive="$temp_archive" \
    --gzip; then
    rm -f -- "$temp_archive"
    printf 'ERROR: mongodump failed for %s. No completed backup was saved.\n' "$db" >&2
    return 1
  fi

  if [[ ! -s "$temp_archive" ]]; then
    rm -f -- "$temp_archive"
    printf 'ERROR: backup archive for %s is empty.\n' "$db" >&2
    return 1
  fi

  if ! gzip -t "$temp_archive"; then
    rm -f -- "$temp_archive"
    printf 'ERROR: backup archive for %s failed gzip integrity validation.\n' "$db" >&2
    return 1
  fi

  mv -- "$temp_archive" "$archive"
  {
    printf 'SOURCE_DATABASE=%s\n' "$db"
    printf 'CREATED_AT=%s\n' "$(date --iso-8601=seconds)"
    printf 'ARCHIVE_FILE=%s\n' "$(basename -- "$archive")"
  } > "$metadata"
  chmod 600 "$archive" "$metadata"

  printf '\nBackup completed and gzip integrity check passed.\n'
  printf 'File: %s\n' "$archive"
  printf 'Size: %s\n' "$(du -h -- "$archive" | awk '{print $1}')"
}

# One action backs up every configured database: PresenceEye, and the
# materials service when MATERIALS_DATABASE is set.
backup_all() {
  local failed=0
  backup_database "$MONGODB_DATABASE" "$MONGODB_URI" || failed=1
  if [[ -n "$MATERIALS_DATABASE" ]]; then
    backup_database "$MATERIALS_DATABASE" "$MATERIALS_MONGODB_URI" || failed=1
  else
    printf '\nMaterials service: MATERIALS_DATABASE is not set in .env, skipped.\n'
  fi
  if ((failed)); then
    printf '\nOne or more backups FAILED. See the messages above.\n' >&2
    return 1
  fi
  printf '\nAll configured backups completed.\n'
}

find_backups() {
  if [[ ! -d "$BACKUP_ROOT" ]]; then
    printf 'No backup directory exists yet.\n'
    return 1
  fi

  mapfile -t BACKUPS < <(find "$BACKUP_ROOT" -type f -name '*.archive.gz' -printf '%T@ %p\n' |
    sort -nr | cut -d' ' -f2-)

  ((${#BACKUPS[@]} > 0))
}

list_backups() {
  printf '\nAvailable backups\n'
  printf '%s\n' '-----------------'
  if ! find_backups; then
    printf 'No backups found in %s\n' "$BACKUP_ROOT"
    return
  fi

  local i=1 archive
  for archive in "${BACKUPS[@]}"; do
    printf '%2d) %-48s %8s\n' "$i" "$(basename -- "$archive")" "$(du -h -- "$archive" | awk '{print $1}')"
    ((i+=1))
  done
}

read_backup_metadata() {
  local archive="$1"
  local metadata="${archive}.meta"
  local source_db=""

  if [[ -f "$metadata" ]]; then
    source_db="$(sed -n 's/^SOURCE_DATABASE=//p' "$metadata" | head -n1)"
  fi

  # Older archives without a metadata file: infer the DB name from filename.
  if [[ -z "$source_db" ]]; then
    source_db="$(basename -- "$archive" | sed -E 's/_[0-9]{8}_[0-9]{6}\.archive\.gz$//')"
  fi

  printf '%s' "$source_db"
}

select_backup() {
  find_backups || {
    printf 'No backups available to restore.\n'
    return 1
  }

  printf '\nSelect a backup:\n'
  local i=1 archive choice
  for archive in "${BACKUPS[@]}"; do
    printf '%2d) %s\n' "$i" "$(basename -- "$archive")"
    ((i+=1))
  done
  printf ' 0) Cancel\n'
  read -r -p 'Selection: ' choice

  [[ "$choice" =~ ^[0-9]+$ ]] || {
    printf 'Invalid selection.\n'
    return 1
  }
  ((choice == 0)) && return 1
  ((choice >= 1 && choice <= ${#BACKUPS[@]})) || {
    printf 'Selection out of range.\n'
    return 1
  }

  SELECTED_BACKUP="${BACKUPS[$((choice-1))]}"
}

restore_backup() {
  local archive source_db destination_db destination_uri mode confirmation
  select_backup || return

  archive="$SELECTED_BACKUP"
  source_db="$(read_backup_metadata "$archive")"

  printf '\nRestore preview\n'
  printf '%s\n' '---------------'
  printf 'Backup:           %s\n' "$(basename -- "$archive")"
  printf 'Backup database:  %s\n' "$source_db"
  printf 'Configured source database: %s\n' "$MONGODB_DATABASE"

  read -r -p "Destination database name [$source_db]: " destination_db
  destination_db="${destination_db:-$source_db}"
  [[ "$destination_db" =~ ^[A-Za-z0-9_-]+$ ]] ||
    die "Destination database name contains unsupported characters."

  printf '\nDestination connection:\n'
  printf 'Press Enter to use the connection URI from .env, or paste another Atlas/local URI.\n'
  read -r -s -p 'Destination MongoDB URI: ' destination_uri
  printf '\n'
  destination_uri="${destination_uri:-$MONGODB_URI}"
  # A database named in the URI makes mongorestore skip every other database
  # (restoring would report 0 documents); the target is set with --nsTo instead.
  destination_uri="$(printf '%s' "$destination_uri" | sed -E 's#^([a-z+]+://[^/?]+)/[^?]*#\1/#')"

  printf '\nRestore mode:\n'
  printf '1) Safe merge (does not drop existing collections; duplicate documents may cause errors)\n'
  printf '2) Replace collections (drops matching destination collections before restoring)\n'
  read -r -p 'Choose mode [1]: ' mode
  mode="${mode:-1}"
  [[ "$mode" == "1" || "$mode" == "2" ]] || {
    printf 'Invalid restore mode.\n'
    return 1
  }

  if [[ "$mode" == "2" ]]; then
    printf '\nWARNING: matching collections in destination database "%s" will be dropped.\n' "$destination_db"
    printf 'This does not drop unrelated databases or collections.\n'
    read -r -p "Type REPLACE to continue: " confirmation
    [[ "$confirmation" == "REPLACE" ]] || {
      printf 'Restore cancelled.\n'
      return
    }
  else
    read -r -p "Restore into database \"$destination_db\"? Type RESTORE to continue: " confirmation
    [[ "$confirmation" == "RESTORE" ]] || {
      printf 'Restore cancelled.\n'
      return
    }
  fi

  printf '\nChecking archive integrity...\n'
  gzip -t "$archive" || die "Archive integrity check failed."

  local -a restore_args
  restore_args=(
    "--uri=$destination_uri"
    "--archive=$archive"
    "--gzip"
    "--nsFrom=${source_db}.*"
    "--nsTo=${destination_db}.*"
  )
  [[ "$mode" == "2" ]] && restore_args+=(--drop)

  printf '\nStarting restore...\n'
  mongorestore "${restore_args[@]}"
  printf '\nRestore command completed. Review the mongorestore output for any warnings or errors.\n'
}

edit_configuration() {
  local editor="${EDITOR:-nano}"
  printf '\nOpening %s\n' "$ENV_FILE"
  "$editor" "$ENV_FILE"
  chmod 600 "$ENV_FILE" 2>/dev/null || true
  printf '\nConfiguration editor closed. Settings will be reloaded on the next menu action.\n'
}

show_configuration() {
  printf '\nCurrent configuration\n'
  printf '%s\n' '---------------------'
  printf 'Database:   %s\n' "$MONGODB_DATABASE"
  printf 'Materials:  %s\n' "${MATERIALS_DATABASE:-[not set]}"
  printf 'Backup dir: %s\n' "$BACKUP_ROOT"
  printf 'URI:        [hidden]\n'
  printf '\nUse "Edit configuration" to change the source cluster or database.\n'
}

main_menu() {
  while true; do
    load_config
    printf '\n========================================\n'
    printf '   PresenceEye MongoDB Backup Utility\n'
    printf '========================================\n'
    printf 'Source database: %s\n' "$MONGODB_DATABASE"
    [[ -n "$MATERIALS_DATABASE" ]] && printf 'Materials database: %s\n' "$MATERIALS_DATABASE"
    printf '\n'
    printf '1) Create backup (all configured databases)\n'
    printf '2) List backups\n'
    printf '3) Restore backup\n'
    printf '4) View configuration\n'
    printf '5) Edit configuration (.env)\n'
    printf '0) Exit\n'
    read -r -p 'Choose an option: ' choice

    case "$choice" in
      1) backup_all || true; pause ;;
      2) list_backups; pause ;;
      3) restore_backup; pause ;;
      4) show_configuration; pause ;;
      5) edit_configuration; pause ;;
      0) printf 'Goodbye.\n'; exit 0 ;;
      *) printf 'Invalid option.\n'; pause ;;
    esac
  done
}

main() {
  [[ -f "$ENV_FILE" ]] || die "Create $ENV_FILE first. See .env.example."
  ensure_private_config
  check_dependencies || exit 1
  main_menu
}

main "$@"
