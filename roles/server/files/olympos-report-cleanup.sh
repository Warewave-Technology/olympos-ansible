#!/bin/sh
# olympos-report-cleanup <archive dir> <days>: deletes the archived scheduled reports below <archive dir> that are
# older than <days> days, installed by olympos-ansible with olympos_report_archive_cleanup (README › Scheduled
# reports). Olympos never deletes an archived report; on an NFS destination keeping them is the storage's job.
# A file counts as a report when its sidecar <file>.tags.json carries "olympos-tier":"report"; the file and its
# sidecar go together, by the sidecar's age. Nothing else is touched: backups in the same directory carry other
# tiers. Empty directories below a reports/ directory are removed afterwards; the reports/ directory itself stays.
set -eu
dir=$1
days=$2
case $days in '' | *[!0-9]*) echo "olympos-report-cleanup: days must be a number, got '$days'" >&2; exit 2 ;; esac
[ -d "$dir" ] || { echo "olympos-report-cleanup: $dir is not a directory" >&2; exit 2; }

# Reports lie in <destination path>/<prefix>/reports/<definition>/<period>/; path and prefix may be empty.
deleted=$(find "$dir" -xdev -type f -name '*.tags.json' -mtime +"$days" \( -path "$dir/reports/*" -o -path "$dir/*/reports/*" \) -exec sh -c '
  for tags; do
    grep -Eq "\"olympos-tier\"[[:space:]]*:[[:space:]]*\"report\"" "$tags" || continue
    rm -f -- "${tags%.tags.json}" "$tags"
    echo "$tags"
  done' sh {} + | wc -l | tr -d ' ')
find "$dir" -xdev -depth -type d \( -path "$dir/reports/*" -o -path "$dir/*/reports/*" \) -empty -delete
echo "olympos-report-cleanup: deleted $deleted report files (and their sidecars) older than $days days below $dir"
