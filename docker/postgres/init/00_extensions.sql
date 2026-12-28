CREATE EXTENSION IF NOT EXISTS postgis;
-- Imposm3 imports into osm_import, then deploys to osm (previous copy goes to osm_backup).
CREATE SCHEMA IF NOT EXISTS osm_import;
CREATE SCHEMA IF NOT EXISTS osm;
CREATE SCHEMA IF NOT EXISTS osm_backup;
