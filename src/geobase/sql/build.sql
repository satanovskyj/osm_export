-- Structuring: osm.* staging tables -> geo.* entities with parent links.
-- Session settings (set by the pipeline): geo.region_level, geo.district_level,
-- geo.city_level, geo.city_district_level, geo.microdistrict_places, geo.place_radius_m.
-- A child gets its parent by containment of its interior point; the smallest
-- containing area wins (paper, Algorithm 1).

-- region ----------------------------------------------------------------------
INSERT INTO geo.region (region_id, name, name_en, katotth, koatuu, center, geom)
SELECT geo.osm_ref(a.osm_id), a.name, NULLIF(a.name_en, ''), NULLIF(a.katotth, ''), NULLIF(a.koatuu, ''),
       ST_PointOnSurface(g.geom), g.geom
FROM osm.admin a, geo.clean_polygon(a.geometry) g(geom)
WHERE a.admin_level = current_setting('geo.region_level')::int AND NOT ST_IsEmpty(g.geom);

CALL geo.index_areas('region', 'geo.region');

-- district (raion of a region) ---------------------------------------------------
INSERT INTO geo.district (district_id, region_id, name, name_en, katotth, koatuu, center, geom)
SELECT geo.osm_ref(a.osm_id), geo.area_at('region', p.pt), a.name, NULLIF(a.name_en, ''),
       NULLIF(a.katotth, ''), NULLIF(a.koatuu, ''), p.pt, g.geom
FROM osm.admin a, geo.clean_polygon(a.geometry) g(geom), ST_PointOnSurface(g.geom) p(pt)
WHERE a.admin_level = current_setting('geo.district_level')::int AND NOT ST_IsEmpty(g.geom);

CALL geo.index_areas('district', 'geo.district');

-- city: admin boundaries, then place=* areas, then place=* nodes ---------------------
INSERT INTO geo.city (city_id, kind, name, name_en, katotth, koatuu, geom_source, center, geom)
SELECT geo.osm_ref(a.osm_id),
       CASE WHEN a.place IN ('city', 'town', 'village', 'hamlet') THEN a.place ELSE 'village' END,
       a.name, NULLIF(a.name_en, ''), NULLIF(a.katotth, ''), NULLIF(a.koatuu, ''),
       'osm', ST_PointOnSurface(g.geom), g.geom
FROM osm.admin a, geo.clean_polygon(a.geometry) g(geom)
WHERE NOT ST_IsEmpty(g.geom)
  AND (a.place IN ('city', 'town', 'village', 'hamlet')
       OR (a.admin_level = current_setting('geo.city_level')::int AND COALESCE(a.place, '') = ''));

CALL geo.index_areas('city', 'geo.city');

INSERT INTO geo.city (city_id, kind, name, name_en, population, geom_source, center, geom)
SELECT geo.osm_ref(pa.osm_id), pa.place, pa.name, NULLIF(pa.name_en, ''), pa.population,
       'osm', p.pt, g.geom
FROM osm.place_areas pa, geo.clean_polygon(pa.geometry) g(geom), ST_PointOnSurface(g.geom) p(pt)
WHERE pa.place IN ('city', 'town', 'village', 'hamlet')
  AND NOT ST_IsEmpty(g.geom)
  AND geo.area_at('city', p.pt) IS NULL
ON CONFLICT DO NOTHING;

CALL geo.index_areas('city', 'geo.city');

-- Settlements mapped only as a node get a placeholder disc; it is replaced by the
-- hull of their houses at the end of the build.
INSERT INTO geo.city (city_id, kind, name, name_en, population, geom_source, center, geom)
SELECT 'n' || pl.osm_id, pl.place, pl.name, NULLIF(pl.name_en, ''), pl.population, 'derived',
       pl.geometry, ST_Multi(ST_Buffer(pl.geometry::geography, 300)::geometry)
FROM osm.places pl
WHERE pl.place IN ('city', 'town', 'village', 'hamlet')
  AND geo.area_at('city', pl.geometry) IS NULL;

UPDATE geo.city c
SET population  = COALESCE(c.population, (SELECT max(pl.population) FROM osm.places pl
                                          WHERE pl.name = c.name AND ST_Intersects(c.geom, pl.geometry))),
    region_id   = geo.area_at('region', c.center),
    district_id = geo.area_at('district', c.center);

-- city district --------------------------------------------------------------------
INSERT INTO geo.city_district (city_district_id, city_id, name, name_en, katotth, koatuu, center, geom)
SELECT x.id, x.city_id, x.name, x.name_en, x.katotth, x.koatuu, x.pt, x.geom
FROM (
    SELECT geo.osm_ref(a.osm_id) AS id, a.name, NULLIF(a.name_en, '') AS name_en,
           NULLIF(a.katotth, '') AS katotth, NULLIF(a.koatuu, '') AS koatuu,
           p.pt, g.geom, geo.area_at('city', p.pt) AS city_id
    FROM osm.admin a, geo.clean_polygon(a.geometry) g(geom), ST_PointOnSurface(g.geom) p(pt)
    WHERE a.admin_level = current_setting('geo.city_district_level')::int
      AND COALESCE(NULLIF(a.place, ''), 'borough') = 'borough'
      AND NOT ST_IsEmpty(g.geom)
) x
JOIN geo.city c USING (city_id)
WHERE ST_Area(c.geom) > ST_Area(x.geom);

CALL geo.index_areas('city_district', 'geo.city_district');

-- microdistrict ----------------------------------------------------------------------
-- Mapped areas keep their OSM polygon. Node-only microdistricts get the Voronoi cell of
-- their node, bounded by its city district and the city, minus the mapped areas.
CREATE TEMP TABLE md_seed ON COMMIT DROP AS
SELECT geo.osm_ref(pa.osm_id) AS microdistrict_id, pa.name, NULLIF(pa.name_en, '') AS name_en,
       'osm' AS geom_source, p.pt AS center, g.geom
FROM osm.place_areas pa, geo.clean_polygon(pa.geometry) g(geom), ST_PointOnSurface(g.geom) p(pt)
WHERE pa.place = ANY (string_to_array(current_setting('geo.microdistrict_places'), ','))
  AND NOT ST_IsEmpty(g.geom)
UNION ALL
SELECT 'n' || pl.osm_id, pl.name, NULLIF(pl.name_en, ''), 'derived', pl.geometry, NULL
FROM osm.places pl
WHERE pl.place = ANY (string_to_array(current_setting('geo.microdistrict_places'), ','))
  AND NOT EXISTS (SELECT 1 FROM osm.place_areas pa
                  WHERE pa.name = pl.name AND ST_Intersects(pa.geometry, pl.geometry));

ALTER TABLE md_seed ADD COLUMN city_id text;
UPDATE md_seed SET city_id = geo.area_at('city', center);
DELETE FROM md_seed WHERE city_id IS NULL;

ALTER TABLE md_seed ADD COLUMN city_district_id text;
UPDATE md_seed s
SET city_district_id = d.city_district_id
FROM geo.city_district d
WHERE d.city_district_id = geo.area_at('city_district', s.center) AND d.city_id = s.city_id;

-- Voronoi zones: each city district, plus whatever part of the city has no district
CREATE TEMP TABLE md_zone ON COMMIT DROP AS
SELECT d.city_id, d.city_district_id, geo.clean_polygon(ST_Intersection(d.geom, c.geom)) AS geom
FROM geo.city_district d JOIN geo.city c USING (city_id)
UNION ALL
SELECT c.city_id, NULL,
       geo.clean_polygon(ST_Difference(c.geom, COALESCE(ST_Union(d.geom), 'SRID=4326;POLYGON EMPTY'::geometry)))
FROM geo.city c LEFT JOIN geo.city_district d USING (city_id)
WHERE c.city_id IN (SELECT city_id FROM md_seed)
GROUP BY c.city_id, c.geom;

-- cells are built in 3857: in degrees "nearest" is skewed by latitude
WITH cells AS (
    SELECT z.city_id, z.city_district_id,
           ST_Transform((ST_Dump(ST_VoronoiPolygons(
               ST_Collect(ST_Transform(s.center, 3857)), 0, ST_Transform(z.geom, 3857)))).geom, 4326) AS cell
    FROM md_seed s
    JOIN md_zone z ON z.city_id = s.city_id AND z.city_district_id IS NOT DISTINCT FROM s.city_district_id
    WHERE s.geom_source = 'derived'
    GROUP BY z.city_id, z.city_district_id, z.geom
),
mapped AS (
    SELECT city_id, ST_Union(geom) AS geom FROM md_seed WHERE geom_source = 'osm' GROUP BY city_id
)
UPDATE md_seed s
SET geom = geo.clean_polygon(ST_Difference(
        ST_Intersection(COALESCE(cl.cell, z.geom), z.geom),
        COALESCE(m.geom, 'SRID=4326;POLYGON EMPTY'::geometry)))
FROM md_zone z
LEFT JOIN mapped m USING (city_id)
LEFT JOIN cells cl ON cl.city_id = z.city_id AND cl.city_district_id IS NOT DISTINCT FROM z.city_district_id
WHERE s.geom_source = 'derived'
  AND z.city_id = s.city_id
  AND z.city_district_id IS NOT DISTINCT FROM s.city_district_id
  AND (cl.cell IS NULL OR ST_Intersects(cl.cell, s.center));

INSERT INTO geo.microdistrict (microdistrict_id, city_id, city_district_id, name, name_en, geom_source, center, geom)
SELECT DISTINCT ON (microdistrict_id)
       microdistrict_id, city_id, city_district_id, name, name_en, geom_source, center, geom
FROM md_seed
WHERE geom IS NOT NULL AND NOT ST_IsEmpty(geom);

CALL geo.index_areas('microdistrict', 'geo.microdistrict');

-- street ----------------------------------------------------------------------------
INSERT INTO geo.street (street_id, city_id, name, name_en, old_names, street_type, osm_way_ids, length_m, center, geom)
SELECT 's' || left(md5(w.city_id || '|' || w.norm), 16),
       w.city_id,
       mode() WITHIN GROUP (ORDER BY w.name),
       mode() WITHIN GROUP (ORDER BY w.name_en),
       COALESCE(array_agg(DISTINCT w.old_name) FILTER (WHERE w.old_name IS NOT NULL), '{}'),
       min(w.street_type),
       array_agg(w.osm_id ORDER BY w.osm_id),
       sum(ST_Length(w.geom::geography)),
       ST_ClosestPoint(ST_Collect(w.geom), ST_Centroid(ST_Collect(w.geom))),
       ST_Multi(ST_Collect(w.geom))
FROM (
    SELECT r.osm_id, btrim(r.name) AS name, NULLIF(btrim(r.name_en), '') AS name_en,
           NULLIF(btrim(r.old_name), '') AS old_name, n.norm, n.street_type, r.geometry AS geom,
           geo.city_at(ST_LineInterpolatePoint(r.geometry, 0.5)) AS city_id
    FROM osm.roads r
    JOIN geo.name_norm n ON n.raw = btrim(r.name)
) w
WHERE w.city_id IS NOT NULL
GROUP BY w.city_id, w.norm;

ANALYZE geo.street;

-- house ----------------------------------------------------------------------------
INSERT INTO geo.house (house_id, housenumber, street_raw, postcode, building, levels, center, footprint)
SELECT geo.osm_ref(b.osm_id), btrim(b.housenumber), NULLIF(btrim(b.street), ''),
       NULLIF(btrim(b.postcode), ''), b.building, b.levels, ST_PointOnSurface(g.geom), g.geom
FROM osm.buildings b, geo.clean_polygon(b.geometry) g(geom)
WHERE b.housenumber ~ '\d' AND NOT ST_IsEmpty(g.geom);

ANALYZE geo.house;

-- an address node inside a building with the same address duplicates it
INSERT INTO geo.house (house_id, housenumber, street_raw, postcode, center)
SELECT 'n' || p.osm_id, btrim(p.housenumber), NULLIF(btrim(p.street), ''),
       NULLIF(btrim(p.postcode), ''), p.geometry
FROM osm.addr_points p
WHERE p.housenumber ~ '\d'
  AND NOT EXISTS (
      SELECT 1 FROM geo.house h
      WHERE ST_Intersects(h.footprint, p.geometry)
        AND lower(h.housenumber) = lower(btrim(p.housenumber))
        AND COALESCE(h.street_raw, '') = COALESCE(btrim(p.street), ''));

ANALYZE geo.house;

UPDATE geo.house h
SET city_id          = geo.city_at(h.center),
    city_district_id = geo.area_at('city_district', h.center),
    microdistrict_id = geo.area_at('microdistrict', h.center);

UPDATE geo.house h
SET region_id = c.region_id, district_id = c.district_id
FROM geo.city c
WHERE c.city_id = h.city_id;

-- house -> street: same normalized name in the city; then same name without the
-- street type (e.g. "Хрещатик" / "вулиця Хрещатик"); then a former name (old_name).
UPDATE geo.house h
SET street_id = s.street_id
FROM geo.name_norm n, geo.street s
WHERE n.raw = h.street_raw
  AND s.street_id = 's' || left(md5(h.city_id || '|' || n.norm), 16);

UPDATE geo.house h
SET street_id = (
    SELECT s.street_id
    FROM geo.street s
    JOIN geo.name_norm sn ON sn.raw = s.name
    WHERE s.city_id = h.city_id
      AND sn.core = n.core
      AND (n.street_type IS NULL OR s.street_type IS NULL OR s.street_type = n.street_type)
    ORDER BY s.geom <-> h.center
    LIMIT 1)
FROM geo.name_norm n
WHERE h.street_id IS NULL AND n.raw = h.street_raw AND n.core <> '';

UPDATE geo.house h
SET street_id = (
    SELECT s.street_id
    FROM geo.street s
    JOIN geo.name_norm o ON o.raw = ANY (s.old_names)
    WHERE s.city_id = h.city_id AND o.norm = n.norm
    ORDER BY s.geom <-> h.center
    LIMIT 1)
FROM geo.name_norm n
WHERE h.street_id IS NULL AND n.raw = h.street_raw;

-- node-only settlements: hull of their houses ---------------------------------------
UPDATE geo.city c
SET geom = ST_Multi(ST_Buffer(ST_ConvexHull(hs.pts)::geography, 100)::geometry)
FROM (SELECT city_id, ST_Collect(center) AS pts, count(*) AS n FROM geo.house GROUP BY city_id) hs
WHERE c.geom_source = 'derived' AND hs.city_id = c.city_id AND hs.n >= 3;

-- a house without a street is not an address: drop it, but only after the hulls above used it
CREATE TEMP TABLE dropped_house AS
SELECT CASE WHEN city_id IS NULL THEN 'outside_city'
            WHEN street_raw IS NULL THEN 'no_street_tag'
            ELSE 'street_not_in_osm' END AS reason
FROM geo.house WHERE street_id IS NULL;

DELETE FROM geo.house WHERE street_id IS NULL;
ALTER TABLE geo.house ALTER COLUMN street_id SET NOT NULL, ALTER COLUMN city_id SET NOT NULL;
