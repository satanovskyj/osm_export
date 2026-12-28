DROP SCHEMA IF EXISTS geo CASCADE;
CREATE SCHEMA geo;

-- Ids are OSM references: 'r123' relation, 'w123' way, 'n123' node.
-- Streets are merged from many ways, their id is a hash of (city_id, normalized name).

CREATE TABLE geo.region (
    region_id   text PRIMARY KEY,
    name        text NOT NULL,
    name_en     text,
    katotth     text,
    koatuu      text,
    center      geometry(Point, 4326) NOT NULL,
    geom        geometry(MultiPolygon, 4326) NOT NULL
);

CREATE TABLE geo.district (
    district_id text PRIMARY KEY,
    region_id   text REFERENCES geo.region,
    name        text NOT NULL,
    name_en     text,
    katotth     text,
    koatuu      text,
    center      geometry(Point, 4326) NOT NULL,
    geom        geometry(MultiPolygon, 4326) NOT NULL
);

CREATE TABLE geo.city (
    city_id     text PRIMARY KEY,
    region_id   text REFERENCES geo.region,
    district_id text REFERENCES geo.district,
    kind        text NOT NULL CHECK (kind IN ('city', 'town', 'village', 'hamlet')),
    name        text NOT NULL,
    name_en     text,
    population  integer,
    katotth     text,
    koatuu      text,
    geom_source text NOT NULL CHECK (geom_source IN ('osm', 'derived')),
    center      geometry(Point, 4326) NOT NULL,
    geom        geometry(MultiPolygon, 4326) NOT NULL
);

CREATE TABLE geo.city_district (
    city_district_id text PRIMARY KEY,
    city_id          text NOT NULL REFERENCES geo.city,
    name             text NOT NULL,
    name_en          text,
    katotth          text,
    koatuu           text,
    center           geometry(Point, 4326) NOT NULL,
    geom             geometry(MultiPolygon, 4326) NOT NULL
);

CREATE TABLE geo.microdistrict (
    microdistrict_id text PRIMARY KEY,
    city_id          text NOT NULL REFERENCES geo.city,
    city_district_id text REFERENCES geo.city_district,
    name             text NOT NULL,
    name_en          text,
    geom_source      text NOT NULL CHECK (geom_source IN ('osm', 'derived')),
    center           geometry(Point, 4326) NOT NULL,
    geom             geometry(MultiPolygon, 4326) NOT NULL
);

CREATE TABLE geo.street (
    street_id   text PRIMARY KEY,
    city_id     text NOT NULL REFERENCES geo.city,
    name        text NOT NULL,
    name_en     text,
    old_names   text[] NOT NULL DEFAULT '{}',
    street_type text,
    osm_way_ids bigint[] NOT NULL,
    length_m    double precision NOT NULL,
    center      geometry(Point, 4326) NOT NULL,
    geom        geometry(MultiLineString, 4326) NOT NULL
);

CREATE TABLE geo.house (
    house_id         text PRIMARY KEY,
    street_id        text REFERENCES geo.street,
    microdistrict_id text REFERENCES geo.microdistrict,
    city_district_id text REFERENCES geo.city_district,
    city_id          text REFERENCES geo.city,
    district_id      text REFERENCES geo.district,
    region_id        text REFERENCES geo.region,
    housenumber      text NOT NULL,
    street_raw       text,
    place_raw        text,
    postcode         text,
    building         text,
    levels           integer,
    center           geometry(Point, 4326) NOT NULL,
    footprint        geometry(MultiPolygon, 4326)
);

-- η(raw) for every street name seen in the source, filled by the pipeline before build.sql.
CREATE TABLE geo.name_norm (
    raw         text PRIMARY KEY,
    norm        text NOT NULL,
    core        text NOT NULL,
    street_type text
);

-- Subdivided polygons of all areal entities: one GiST index answers
-- "which <kind> contains this point" in O(log m + k) (paper, Corollary 1).
CREATE TABLE geo.area_index (
    kind    text NOT NULL,
    id      text NOT NULL,
    area_m2 double precision NOT NULL,
    geom    geometry(Polygon, 4326) NOT NULL
);
CREATE INDEX ON geo.area_index USING gist (geom);

CREATE FUNCTION geo.osm_ref(osm_id bigint) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN osm_id < 0 THEN 'r' || -osm_id ELSE 'w' || osm_id END
$$;

CREATE FUNCTION geo.clean_polygon(g geometry) RETURNS geometry
LANGUAGE sql IMMUTABLE AS $$
    SELECT ST_Multi(ST_CollectionExtract(ST_MakeValid(g), 3))
$$;

CREATE FUNCTION geo.es_shape(g geometry) RETURNS geometry
LANGUAGE sql IMMUTABLE AS $$
    -- Lucene rejects zero-area holes and rings that self-intersect after GeoJSON rounding
    -- (6 decimals): close slivers with a ~10 cm mitre buffer, then snap to that grid.
    SELECT CASE WHEN ST_Dimension(g) = 2
                THEN geo.clean_polygon(ST_SnapToGrid(ST_Buffer(g, 0.000001, 'join=mitre'), 0.000001))
                ELSE ST_SnapToGrid(g, 0.000001) END
$$;

CREATE FUNCTION geo.area_at(p_kind text, p_point geometry) RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT id FROM geo.area_index
    WHERE kind = p_kind AND ST_Intersects(geom, p_point)
    ORDER BY area_m2
    LIMIT 1
$$;

CREATE PROCEDURE geo.index_areas(p_kind text, p_table regclass, p_where text DEFAULT 'true')
LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM geo.area_index WHERE kind = p_kind;
    EXECUTE format(
        'INSERT INTO geo.area_index (kind, id, area_m2, geom)
         SELECT %L, t.%I, ST_Area(t.geom::geography), d.geom
         FROM %s t, ST_Subdivide(t.geom, 256) d(geom)
         WHERE GeometryType(d.geom) = ''POLYGON'' AND %s',
        p_kind, p_kind || '_id', p_table, p_where);
    ANALYZE geo.area_index;
END
$$;

-- City of a point: the smallest settlement polygon from OSM, otherwise the nearest
-- settlement known only as a place node.
CREATE FUNCTION geo.city_at(p_point geometry) RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT COALESCE(
        geo.area_at('city', p_point),
        (SELECT c.city_id FROM geo.city c
         WHERE c.geom_source = 'derived'
           AND ST_DWithin(c.center::geography, p_point::geography,
                          current_setting('geo.place_radius_m')::float8)
         ORDER BY c.center <-> p_point
         LIMIT 1)
    )
$$;

CREATE INDEX ON geo.city USING gist (center);
CREATE INDEX ON geo.street (city_id);
CREATE INDEX ON geo.street USING gist (geom);
CREATE INDEX ON geo.house USING gist (center);
CREATE INDEX ON geo.house USING gist (footprint);
CREATE INDEX ON geo.house (street_id);
CREATE INDEX ON geo.name_norm (norm);

-- One row per entity in the shape of the search document.
-- parent is the nearest existing ancestor, so the tree has no gaps.
CREATE VIEW geo.export AS
SELECT 'region' AS type, r.region_id AS id, r.name, r.name_en, NULL::text[] AS aliases,
       NULL AS kind, NULL AS housenumber, NULL AS postcode, NULL::int AS population, 'osm' AS geom_source,
       NULL AS parent_type, NULL AS parent_id,
       NULL AS region_id, NULL AS district_id, NULL AS city_id, NULL AS city_district_id,
       NULL AS microdistrict_id, NULL AS street_id,
       r.center, ST_SimplifyPreserveTopology(r.geom, 0.001) AS geom
FROM geo.region r
UNION ALL
SELECT 'district', d.district_id, d.name, d.name_en, NULL, NULL, NULL, NULL, NULL, 'osm',
       'region', d.region_id,
       d.region_id, NULL, NULL, NULL, NULL, NULL,
       d.center, ST_SimplifyPreserveTopology(d.geom, 0.001)
FROM geo.district d
UNION ALL
SELECT 'city', c.city_id, c.name, c.name_en, NULL, c.kind, NULL, NULL, c.population, c.geom_source,
       CASE WHEN c.district_id IS NOT NULL THEN 'district' WHEN c.region_id IS NOT NULL THEN 'region' END,
       COALESCE(c.district_id, c.region_id),
       c.region_id, c.district_id, NULL, NULL, NULL, NULL,
       c.center, ST_SimplifyPreserveTopology(c.geom, 0.0002)
FROM geo.city c
UNION ALL
SELECT 'city_district', cd.city_district_id, cd.name, cd.name_en, NULL, NULL, NULL, NULL, NULL, 'osm',
       'city', cd.city_id,
       c.region_id, c.district_id, cd.city_id, NULL, NULL, NULL,
       cd.center, ST_SimplifyPreserveTopology(cd.geom, 0.0002)
FROM geo.city_district cd JOIN geo.city c USING (city_id)
UNION ALL
SELECT 'microdistrict', m.microdistrict_id, m.name, m.name_en, NULL, NULL, NULL, NULL, NULL, m.geom_source,
       CASE WHEN m.city_district_id IS NOT NULL THEN 'city_district' ELSE 'city' END,
       COALESCE(m.city_district_id, m.city_id),
       c.region_id, c.district_id, m.city_id, m.city_district_id, NULL, NULL,
       m.center, ST_SimplifyPreserveTopology(m.geom, 0.0001)
FROM geo.microdistrict m JOIN geo.city c USING (city_id)
UNION ALL
SELECT 'street', s.street_id, s.name, s.name_en, NULLIF(s.old_names, '{}'), s.street_type, NULL, NULL, NULL, 'osm',
       'city', s.city_id,
       c.region_id, c.district_id, s.city_id, NULL, NULL, NULL,
       s.center, ST_SimplifyPreserveTopology(s.geom, 0.00005)
FROM geo.street s JOIN geo.city c USING (city_id)
UNION ALL
SELECT 'house', h.house_id, COALESCE(h.street_raw, h.place_raw), NULL, NULL, h.building, h.housenumber, h.postcode, NULL, 'osm',
       CASE WHEN h.street_id IS NOT NULL THEN 'street'
            WHEN h.microdistrict_id IS NOT NULL THEN 'microdistrict'
            WHEN h.city_district_id IS NOT NULL THEN 'city_district'
            WHEN h.city_id IS NOT NULL THEN 'city'
            WHEN h.district_id IS NOT NULL THEN 'district'
            WHEN h.region_id IS NOT NULL THEN 'region' END,
       COALESCE(h.street_id, h.microdistrict_id, h.city_district_id, h.city_id, h.district_id, h.region_id),
       h.region_id, h.district_id, h.city_id, h.city_district_id, h.microdistrict_id, h.street_id,
       h.center, COALESCE(h.footprint, h.center)
FROM geo.house h;
