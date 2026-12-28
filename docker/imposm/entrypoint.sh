#!/usr/bin/env bash
set -euo pipefail

: "${OSM_PBF_URL:?}" "${POSTGRES_HOST:?}" "${POSTGRES_DB:?}" "${POSTGRES_USER:?}" "${POSTGRES_PASSWORD:?}"

SOURCE=/data/source.osm.pbf
REGION=/data/region.osm.pbf
log() { printf '[importer %s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }

if [[ ! -s "$SOURCE" || "${OSM_FORCE_DOWNLOAD:-false}" == "true" ]]; then
  log "downloading $OSM_PBF_URL"
  curl -fsSL --retry 3 -o "$SOURCE.part" "$OSM_PBF_URL"
  if curl -fsSL -o "$SOURCE.md5" "$OSM_PBF_URL.md5"; then
    [[ "$(cut -d' ' -f1 "$SOURCE.md5")" == "$(md5sum "$SOURCE.part" | cut -d' ' -f1)" ]] \
      || { log "md5 mismatch"; exit 1; }
  fi
  mv "$SOURCE.part" "$SOURCE"
else
  log "using existing $SOURCE (OSM_FORCE_DOWNLOAD=true to refresh)"
fi

INPUT="$SOURCE"
if [[ -n "${OSM_CLIP_BBOX:-}" ]]; then
  log "clipping to $OSM_CLIP_BBOX"
  # 'smart' keeps boundary relations that cross the box complete
  osmium extract --bbox "$OSM_CLIP_BBOX" --strategy smart -S types=multipolygon,boundary \
    --overwrite -o "$REGION" "$SOURCE"
  INPUT="$REGION"
fi
osmium fileinfo --extended --json "$INPUT" > /data/fileinfo.json

export PGPASSWORD="$POSTGRES_PASSWORD"
CONN="postgis: host=$POSTGRES_HOST port=${POSTGRES_PORT:-5432} dbname=$POSTGRES_DB user=$POSTGRES_USER sslmode=disable prefix=NONE"
SCHEMAS=(-dbschema-import osm_import -dbschema-production osm -dbschema-backup osm_backup)

log "importing $(basename "$INPUT")"
imposm import -connection "$CONN" -mapping /etc/imposm/mapping.yml -srid 4326 \
  -read "$INPUT" -overwritecache -cachedir /cache -write -optimize -deployproduction "${SCHEMAS[@]}"
imposm import -connection "$CONN" -mapping /etc/imposm/mapping.yml -removebackup "${SCHEMAS[@]}"
log "done"
