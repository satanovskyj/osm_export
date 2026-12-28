"""geobase build | index | all

build  osm.* staging tables -> geo.* entities with parent links
index  geo.* -> Elasticsearch (new index, then alias swap)
"""

import argparse
import json
import logging
import sys
import time
from importlib import resources

import psycopg

from geobase import es
from geobase.config import Settings, get_settings
from geobase.normalize import eta, split_street_type

log = logging.getLogger("geobase")

RAW_STREET_NAMES = """
SELECT DISTINCT btrim(raw) FROM (
    SELECT name FROM osm.roads
    UNION ALL SELECT old_name FROM osm.roads
    UNION ALL SELECT street FROM osm.buildings
    UNION ALL SELECT street FROM osm.addr_points
) t(raw)
WHERE btrim(raw) <> ''
"""

STATS_SQL = """
SELECT
    (SELECT count(*) FROM geo.region) AS regions,
    (SELECT count(*) FROM geo.district) AS districts,
    (SELECT count(*) FROM geo.city) AS cities,
    (SELECT count(*) FROM geo.city WHERE geom_source = 'derived') AS cities_derived,
    (SELECT count(*) FROM geo.city_district) AS city_districts,
    (SELECT count(*) FROM geo.microdistrict) AS microdistricts,
    (SELECT count(*) FROM geo.microdistrict WHERE geom_source = 'derived') AS microdistricts_derived,
    (SELECT count(*) FROM geo.street) AS streets,
    (SELECT count(*) FROM geo.house) AS houses,
    (SELECT count(*) FROM geo.house WHERE city_id IS NOT NULL) AS houses_in_city,
    (SELECT count(*) FROM geo.house WHERE street_raw IS NOT NULL) AS houses_with_street_tag,
    (SELECT count(*) FROM geo.house WHERE street_id IS NOT NULL) AS houses_with_street,
    (SELECT count(*) FROM geo.house WHERE microdistrict_id IS NOT NULL) AS houses_in_microdistrict
"""


def sql(name: str) -> str:
    return (resources.files("geobase") / "sql" / name).read_text(encoding="utf-8")


def connect(settings: Settings) -> psycopg.Connection:
    conn = psycopg.connect(
        host=settings.postgres_host, port=settings.postgres_port, dbname=settings.postgres_db,
        user=settings.postgres_user, password=settings.postgres_password.get_secret_value(),
        autocommit=True, application_name="geobase",
    )
    for key, value in settings.sql_settings().items():
        conn.execute("SELECT set_config(%s, %s, false)", (key, value))
    return conn


def build(conn: psycopg.Connection) -> dict:
    with conn.transaction():
        conn.execute(sql("schema.sql"))

        raw_names = [r[0] for r in conn.execute(RAW_STREET_NAMES)]
        with conn.cursor().copy("COPY geo.name_norm (raw, norm, core, street_type) FROM STDIN") as copy:
            for raw in raw_names:
                norm = eta(raw)
                copy.write_row((raw, norm, *split_street_type(norm)))
        log.info("normalized %d street names", len(raw_names))

        conn.execute(sql("build.sql"))

    cur = conn.execute(STATS_SQL)
    stats = dict(zip([c.name for c in cur.description], cur.fetchone(), strict=True))
    houses = stats["houses"] or 1
    stats["house_city_rate"] = round(stats["houses_in_city"] / houses, 4)
    stats["house_street_rate"] = round(stats["houses_with_street"] / (stats["houses_with_street_tag"] or 1), 4)
    stats["house_microdistrict_rate"] = round(stats["houses_in_microdistrict"] / houses, 4)
    return stats


def main() -> int:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    logging.getLogger("elastic_transport").setLevel(logging.WARNING)
    parser = argparse.ArgumentParser(prog="geobase")
    parser.add_argument("command", choices=["build", "index", "all"])
    command = parser.parse_args().command

    settings = get_settings()
    with connect(settings) as conn:
        if conn.execute("SELECT to_regclass('osm.admin')").fetchone()[0] is None:
            log.error("schema osm is empty: run the importer first")
            return 1
        if command in ("build", "all"):
            started = time.monotonic()
            stats = build(conn)
            log.info("build done in %.1fs", time.monotonic() - started)
            print(json.dumps(stats, indent=2))
        if command in ("index", "all"):
            started = time.monotonic()
            es.rebuild(conn, settings)
            log.info("index done in %.1fs", time.monotonic() - started)
    return 0


if __name__ == "__main__":
    sys.exit(main())
