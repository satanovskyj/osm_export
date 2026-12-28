import json
import logging
import re
import time
from collections.abc import Iterator
from typing import Any

import psycopg
from elasticsearch import Elasticsearch, helpers
from psycopg.rows import dict_row

from geobase.config import Settings
from geobase.normalize import eta, housenumber

log = logging.getLogger(__name__)

LEVELS = ["region", "district", "city", "city_district", "microdistrict", "street", "house"]
AREA_TYPES = LEVELS[:5]

_text_ac = {
    "type": "text",
    "analyzer": "folded",
    "fields": {"ac": {"type": "text", "analyzer": "folded_prefix", "search_analyzer": "folded"}},
}
_norm_ac = {
    "type": "text",
    "analyzer": "norm",
    "fields": {"ac": {"type": "text", "analyzer": "norm_prefix", "search_analyzer": "norm"}},
}
_ref = {"properties": {"id": {"type": "keyword"}, "name": {"type": "keyword", "index": False}}}

INDEX_BODY = {
    "settings": {
        "number_of_shards": 1,
        "number_of_replicas": 0,
        "refresh_interval": "-1",
        "analysis": {
            "filter": {"prefix": {"type": "edge_ngram", "min_gram": 1, "max_gram": 20}},
            "char_filter": {"quotes": {"type": "pattern_replace", "pattern": "['’ʼ`´‘]", "replacement": ""}},
            "analyzer": {
                "folded": {"tokenizer": "standard", "char_filter": ["quotes"], "filter": ["lowercase", "asciifolding"]},
                "folded_prefix": {"tokenizer": "standard", "char_filter": ["quotes"],
                                  "filter": ["lowercase", "asciifolding", "prefix"]},
                # name_norm is already η(name): split on whitespace only
                "norm": {"tokenizer": "whitespace"},
                "norm_prefix": {"tokenizer": "whitespace", "filter": ["prefix"]},
            },
        },
    },
    "mappings": {
        "dynamic": "strict",
        "properties": {
            "type": {"type": "keyword"},
            "id": {"type": "keyword"},
            "kind": {"type": "keyword"},
            "name": _text_ac,
            "name_en": _text_ac,
            "aliases": _text_ac,
            "name_norm": _norm_ac,
            "label": {"type": "text", "analyzer": "folded"},
            "label_norm": _norm_ac,
            "housenumber": {"type": "keyword"},
            "postcode": {"type": "keyword"},
            "population": {"type": "integer"},
            "geom_source": {"type": "keyword"},
            "parent": {"properties": {"type": {"type": "keyword"}, "id": {"type": "keyword"}}},
            "ancestors": {"properties": {level: _ref for level in LEVELS[:-1]}},
            "ancestor_keys": {"type": "keyword"},
            "location": {"type": "geo_point"},
            "geometry": {"type": "geo_shape", "ignore_malformed": True},
        },
    },
}


def client(settings: Settings) -> Elasticsearch:
    return Elasticsearch(
        settings.elastic_url,
        basic_auth=(settings.elastic_user, settings.elastic_password.get_secret_value()),
        request_timeout=120,
        retry_on_timeout=True,
    )


EXPORT_SQL = """
SELECT type, id, name, name_en, aliases, kind, housenumber, postcode, population, geom_source,
       parent_type, parent_id, region_id, district_id, city_id, city_district_id, microdistrict_id, street_id,
       ST_X(center) AS lon, ST_Y(center) AS lat, ST_AsGeoJSON(geo.es_shape(geom), 6) AS geometry
FROM geo.export
WHERE type = %s
"""


def _documents(conn: psycopg.Connection) -> Iterator[dict[str, Any]]:
    names: dict[tuple[str, str], str] = {}
    for level in LEVELS:
        with conn.cursor(name=f"export_{level}", row_factory=dict_row) as cur:
            cur.itersize = 2000
            cur.execute(EXPORT_SQL, (level,))
            for row in cur:
                doc = _document(row, names)
                if level != "house":
                    names[(level, row["id"])] = doc["name"]
                yield {"_index": None, "_id": f"{level}:{row['id']}", "_source": doc}


def _document(row: dict[str, Any], names: dict[tuple[str, str], str]) -> dict[str, Any]:
    ancestors = {}
    for level in LEVELS[:-1]:
        ancestor_id = row[f"{level}_id"]
        if ancestor_id:
            ancestors[level] = {"id": ancestor_id, "name": names.get((level, ancestor_id))}

    if row["type"] == "house":
        name = f"{ancestors['street']['name']} {row['housenumber']}"
    else:
        name = row["name"]

    context = [ancestors[lv]["name"] for lv in ("microdistrict", "city_district", "city", "district", "region")
               if lv in ancestors and ancestors[lv]["name"]]
    label = ", ".join(dict.fromkeys([name, *context]))

    doc = {
        "type": row["type"],
        "id": row["id"],
        "kind": row["kind"],
        "name": name,
        "name_en": row["name_en"],
        "aliases": row["aliases"],
        "name_norm": eta(name),
        "label": label,
        "label_norm": eta(label),
        "housenumber": housenumber(row["housenumber"]) if row["housenumber"] else None,
        "postcode": row["postcode"],
        "population": row["population"],
        "geom_source": row["geom_source"],
        "parent": {"type": row["parent_type"], "id": row["parent_id"]} if row["parent_id"] else None,
        "ancestors": ancestors or None,
        "ancestor_keys": [f"{lv}:{a['id']}" for lv, a in ancestors.items()] or None,
        "location": {"lat": row["lat"], "lon": row["lon"]},
        "geometry": json.loads(row["geometry"]),
    }
    return {k: v for k, v in doc.items() if v is not None}


def rebuild(conn: psycopg.Connection, settings: Settings) -> dict[str, int]:
    es = client(settings)
    alias = settings.es_index
    index = f"{alias}_{time.strftime('%Y%m%d%H%M%S')}"
    created = es.indices.create(index=index, **INDEX_BODY)
    if not created["shards_acknowledged"]:
        es.indices.delete(index=index)
        raise RuntimeError("Elasticsearch cannot allocate a new index, most likely its disk is full")

    def actions():
        for action in _documents(conn):
            action["_index"] = index
            yield action

    ok, errors = 0, []
    with conn.transaction():
        for success, info in helpers.streaming_bulk(es, actions(), chunk_size=1000, raise_on_error=False):
            if success:
                ok += 1
            else:
                errors.append(info)
    if errors:
        es.indices.delete(index=index)
        raise RuntimeError(f"{len(errors)} documents not indexed, {alias} is unchanged; first error: {errors[0]}")

    es.indices.put_settings(index=index, settings={"refresh_interval": "1s"})
    es.indices.refresh(index=index)
    old = list(es.indices.get_alias(name=alias)) if es.indices.exists_alias(name=alias) else []
    es.indices.update_aliases(actions=[{"add": {"index": index, "alias": alias}}]
                              + [{"remove": {"index": i, "alias": alias}} for i in old])
    for i in old:
        es.indices.delete(index=i)
    ignored = es.count(index=index, query={"exists": {"field": "_ignored"}})["count"]
    log.info("%s -> %s: %d documents, %d with malformed geometry", alias, index, ok, ignored)
    return {"documents": ok, "malformed_geometry": ignored}


_HOUSENUMBER = re.compile(r"^\d+[\w/\-]*$")


def search_query(q: str, types: list[str] | None, within: str | None,
                 lat: float | None, lon: float | None) -> dict[str, Any]:
    q_norm = eta(q)
    tokens = q.replace(",", " ").split()
    numbers = [housenumber(t) for t in tokens if _HOUSENUMBER.match(t)]
    text = eta(" ".join(t for t in tokens if not _HOUSENUMBER.match(t)))
    fuzzy = {"fuzziness": "AUTO", "prefix_length": 1, "minimum_should_match": "2<75%"}
    matches = [
        {"match": {"label_norm": {"query": q_norm, "boost": 2, **fuzzy}}},
        {"match": {"label_norm.ac": {"query": q_norm, "operator": "and", "boost": 1.5}}},
        {"match": {"name_norm": {"query": q_norm, "boost": 1.5, **fuzzy}}},
        {"match": {"name": {"query": q, **fuzzy}}},
        {"match": {"aliases": {"query": q, "boost": 0.7, **fuzzy}}},
    ]
    if numbers and text:  # the street itself, in case it has no house with this number
        matches.append({"bool": {"must": {"match": {"name_norm": {"query": text, "boost": 0.5, **fuzzy}}},
                              "filter": {"term": {"type": "street"}}}})
    should = [{"term": {"housenumber": {"value": n, "boost": 3}}} for n in numbers]
    filters = []
    if types:
        filters.append({"terms": {"type": types}})
    if within:
        filters.append({"term": {"ancestor_keys": within}})

    functions: list[dict[str, Any]] = [
        {"filter": {"terms": {"type": ["region", "city"]}}, "weight": 1.6},
        {"filter": {"terms": {"type": ["district", "city_district", "microdistrict"]}}, "weight": 1.3},
        {"filter": {"term": {"type": "street"}}, "weight": 1.2},
    ]
    if lat is not None and lon is not None:
        functions.append({"gauss": {"location": {"origin": {"lat": lat, "lon": lon}, "scale": "5km"}},
                          "weight": 2})
    return {
        "function_score": {
            "query": {"bool": {"must": {"bool": {"should": matches}}, "should": should, "filter": filters}},
            "functions": functions,
            "score_mode": "sum",
            "boost_mode": "multiply",
        }
    }
