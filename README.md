# geobase

Turns an OpenStreetMap extract into a hierarchical geobase in PostGIS and serves it from
Elasticsearch through an HTTP API with fuzzy search.

Based on Satanovskyi D., Zaslavskyi V. (2026), *A custom OpenStreetMap export and post-processing
pipeline for structured address data: architecture, formal models, and change validation.*

## Entities

Every entity has its own geometry, and every link between entities is computed from geometry.

```
region ─ district ─ city ─ city_district ─ microdistrict ─ street ─ house
(область)  (район)  (місто)  (район міста)   (мікрорайон)   (вулиця) (будинок)
```

| type | OSM source | geometry |
|---|---|---|
| region | `boundary=administrative`, `admin_level=4` | polygon |
| district | `admin_level=6` | polygon |
| city | `place=city/town/village/hamlet` polygons, `admin_level=9`, place nodes | polygon; derived for node-only places |
| city_district | `admin_level=10`, `place=borough`, inside a larger city | polygon |
| microdistrict | `place=suburb` polygons and nodes | polygon; Voronoi-derived for nodes |
| street | named `highway=*` ways grouped by city and normalized name | multilinestring |
| house | buildings and address points with `addr:housenumber` | footprint or point |

A point belongs to the smallest area of each level that contains it (Algorithm 1 in the paper).
Lookups go through `geo.area_index`, which holds subdivided polygons under a GiST index.

When OSM has no polygon, the geometry is derived and the row gets `geom_source = 'derived'`:

- **microdistrict nodes**: Voronoi cells built separately inside each city district (or the part of the city
  without districts), clipped to the city and minus mapped microdistricts, so a cell never crosses a district border;
- **node-only settlements**: a 100 m buffer around the convex hull of their houses, or a 300 m disc if there are fewer than 3 houses.

Houses link to streets by exact normalized name, then by core name with a compatible street type,
then by `old_name`. Every house belongs to a street: buildings whose street is untagged, missing from
the OSM roads or outside any settlement are dropped, and the build reports how many (`dropped_*`).

## Pipeline

1. **Import** (`importer`): downloads the PBF and checks its md5, optionally clips it with
   `OSM_CLIP_BBOX`, then loads it into schema `osm` with Imposm3 ([mapping](docker/imposm/mapping.yml)).
2. **Build** (`geobase build`): recreates schema `geo` ([schema.sql](src/geobase/sql/schema.sql)),
   normalizes street names, and fills and links the tables ([build.sql](src/geobase/sql/build.sql))
   in a single transaction.
3. **Index** (`geobase index`): streams the `geo.export` view into a new Elasticsearch index, then
   swaps the `geo` alias to it.

Name normalization η = case ∘ abbrev ∘ diacritics ∘ translit ([normalize.py](src/geobase/normalize.py))
is idempotent, so `вул. Хрещатик`, `вулиця хрещатик` and `Khreshchatyk street` map to the same key.

## Elasticsearch document

```json
{
  "type": "house", "id": "w123", "name": "вулиця Хрещатик 22", "housenumber": "22",
  "label": "вулиця Хрещатик 22, Печерський район, Київ",
  "parent": {"type": "street", "id": "s9f0c..."},
  "ancestors": {"street": {...}, "city_district": {...}, "city": {...}, "region": {...}},
  "ancestor_keys": ["street:s9f0c...", "city:r421866", "..."],
  "location": [30.52, 50.45], "geometry": {"type": "Polygon", "...": "..."}
}
```

Each document carries `parent` for direct children and `ancestor_keys` for descendant queries at
any depth, so no ES join field is needed. `name_norm` and `label_norm` hold η(text) and are
searched fuzzily and by edge n-grams.

## Run

```bash
make start    # creates .env with random passwords, starts the stack, imports and builds data on the first run
make open     # opens the map
```

The first run downloads the Ukraine extract (about 900 MB). `.env.example` clips it to Kyiv oblast;
set `OSM_CLIP_BBOX` in `.env` to change that, then run `make all`.

| command | |
|---|---|
| `make status`, `make logs` | containers and row counts; service logs |
| `make import`, `make build`, `make index`, `make all` | one stage, or all of them again |
| `make psql`, `make test` | database shell; unit tests |
| `make generator-dump` | writes the geobase to `data/osm_export.jsonl` of the text generator in `GENERATOR_DIR` |
| `make down`, `make clean` | stop; stop and delete the data volumes |

The map at `/map` shows every level, search and the parents of each object. Derived borders are dashed.
It loads Leaflet and map tiles from the internet.

All ports are bound to 127.0.0.1. Secrets are read only from `.env`, which git ignores.

| variable | meaning |
|---|---|
| `OSM_PBF_URL`, `OSM_CLIP_BBOX` | source extract and optional `min_lon,min_lat,max_lon,max_lat` clip |
| `REGION_LEVEL` … `CITY_DISTRICT_LEVEL` | `admin_level` per entity (defaults match Ukraine: 4/6/9/10) |
| `MICRODISTRICT_PLACES` | comma-separated `place` values treated as microdistricts |
| `PLACE_RADIUS_M` | radius for attaching streets and houses to node-only settlements |
| `API_KEY` | when set, `/v1/*` requires the `X-API-Key` header |

## API

| endpoint | |
|---|---|
| `GET /v1/search?q=&type=&within=city:r421866&lat=&lon=` | fuzzy search; `within` limits results to descendants |
| `GET /v1/objects/{type}/{id}?geometry=true` | a single object |
| `GET /v1/objects/{type}/{id}/children?child_type=` | direct children, or all descendants of `child_type` |
| `GET /v1/reverse?lat=&lon=` | containing areas at every level plus the nearest house |
| `GET /v1/nearby?lat=&lon=&radius_m=&type=` | objects nearest first |
| `GET /v1/within?bbox=&type=` | objects intersecting a bbox |
| `GET /map` | map viewer |
| `GET /health` | 200 once the index alias exists |

OpenAPI docs are at `/docs`.

## Reference run

Kyiv city bbox `30.23,50.21,30.83,50.59` from the Ukraine extract: build took 11 s, indexing 9 s,
and produced 86 493 documents.

| regions | districts | cities | city districts | microdistricts | streets | houses |
|---|---|---|---|---|---|---|
| 2 | 6 | 95 (16 derived) | 10 | 70 (63 derived) | 6 234 | 80 076 |

Dropped houses: 1 778 without a street tag, 556 whose street is not among the OSM roads, 869 outside
any settlement.

## Limitations

- Full rebuild only; no replication or diff updates.
- About 4% of numbered buildings are dropped because they have no resolvable street. Villages without
  street names in OSM lose all their houses.
- Derived geometries are approximations and are flagged with `geom_source = 'derived'`.
- A few footprints that PostGIS accepts are rejected by ES `geo_shape`. They stay searchable by `location`
  but have no `geometry` (2 in the reference run).
- Changeset anomaly scoring (Algorithm 3 of the paper) is not included.

## License

The code is under the [MIT License](LICENSE). OpenStreetMap data is © OpenStreetMap contributors and
stays under the [ODbL](https://opendatacommons.org/licenses/odbl/), including databases derived from it.
