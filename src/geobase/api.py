import secrets
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Annotated, Any, Literal

from elasticsearch import ApiError, AsyncElasticsearch, NotFoundError, TransportError
from fastapi import Depends, FastAPI, Header, HTTPException, Query, Request, Response
from fastapi.responses import FileResponse

from geobase.config import get_settings
from geobase.es import AREA_TYPES, LEVELS, search_query

EntityType = Literal["region", "district", "city", "city_district", "microdistrict", "street", "house"]
Lat = Annotated[float, Query(ge=-90, le=90)]
Lon = Annotated[float, Query(ge=-180, le=180)]

settings = get_settings()


@asynccontextmanager
async def lifespan(app: FastAPI):
    app.state.es = AsyncElasticsearch(
        settings.elastic_url,
        basic_auth=(settings.elastic_user, settings.elastic_password.get_secret_value()),
        request_timeout=10,
    )
    yield
    await app.state.es.close()


def require_key(x_api_key: Annotated[str | None, Header()] = None) -> None:
    expected = settings.api_key.get_secret_value()
    if expected and not secrets.compare_digest(x_api_key or "", expected):
        raise HTTPException(401, "invalid or missing X-API-Key")


app = FastAPI(title="Geobase API", version="0.2.0", lifespan=lifespan)
v1 = Depends(require_key)


def es(request: Request) -> AsyncElasticsearch:
    return request.app.state.es


ES = Annotated[AsyncElasticsearch, Depends(es)]


def _hit(h: dict[str, Any], geometry: bool = False, distance: bool = False) -> dict[str, Any]:
    src = h["_source"]
    if not geometry:
        src.pop("geometry", None)
    src.pop("name_norm", None)
    src.pop("label_norm", None)
    src.pop("ancestor_keys", None)
    if h.get("_score") is not None:
        src["score"] = round(h["_score"], 3)
    if distance:
        src["distance_m"] = round(h["sort"][0], 1)
    return src


async def _search(client: AsyncElasticsearch, **body) -> list[dict[str, Any]]:
    try:
        resp = await client.search(index=settings.es_index, **body)
    except NotFoundError:
        raise HTTPException(503, "index is not built yet") from None
    return resp["hits"]["hits"]


def _key(type_: str, id_: str) -> str:
    return f"{type_}:{id_}"


@app.get("/health")
async def health(client: ES, response: Response) -> dict[str, str]:
    try:
        ready = await client.indices.exists_alias(name=settings.es_index)
    except (ApiError, TransportError):
        ready = False
    if not ready:
        response.status_code = 503
    return {"status": "ok" if ready else "unavailable"}


@app.get("/map", include_in_schema=False)
async def map_page() -> FileResponse:
    return FileResponse(Path(__file__).parent / "map.html")


@app.get("/v1/search", dependencies=[v1], summary="Fuzzy search with normalized names")
async def search(
    client: ES,
    q: Annotated[str, Query(min_length=1, max_length=200)],
    type: Annotated[list[EntityType] | None, Query()] = None,
    within: Annotated[str | None, Query(description="ancestor as type:id, e.g. city:r421866")] = None,
    lat: Lat | None = None,
    lon: Lon | None = None,
    limit: Annotated[int, Query(ge=1, le=50)] = 10,
) -> list[dict[str, Any]]:
    if (lat is None) != (lon is None):
        raise HTTPException(422, "lat and lon go together")
    hits = await _search(client, query=search_query(q, type, within, lat, lon), size=limit,
                         source_excludes=["geometry"])
    return [_hit(h) for h in hits]


@app.get("/v1/objects/{type}/{id}", dependencies=[v1])
async def get_object(client: ES, type: EntityType, id: str, geometry: bool = True) -> dict[str, Any]:
    try:
        doc = await client.get(index=settings.es_index, id=_key(type, id))
    except NotFoundError:
        raise HTTPException(404, f"{type} {id} not found") from None
    return _hit(doc, geometry)


@app.get("/v1/objects/{type}/{id}/children", dependencies=[v1],
         summary="Direct children, or all descendants of child_type")
async def children(
    client: ES,
    type: EntityType,
    id: str,
    child_type: EntityType | None = None,
    limit: Annotated[int, Query(ge=1, le=1000)] = 100,
    offset: Annotated[int, Query(ge=0, le=9000)] = 0,
) -> list[dict[str, Any]]:
    if child_type:
        filters = [{"term": {"ancestor_keys": _key(type, id)}}, {"term": {"type": child_type}}]
    else:
        filters = [{"term": {"parent.type": type}}, {"term": {"parent.id": id}}]
    hits = await _search(client, query={"bool": {"filter": filters}}, size=limit, from_=offset,
                         sort=[{"type": "asc"}, {"id": "asc"}], source_excludes=["geometry"])
    return [_hit(h) for h in hits]


@app.get("/v1/reverse", dependencies=[v1], summary="Areas containing a point and the nearest house")
async def reverse(client: ES, lat: Lat, lon: Lon,
                  radius_m: Annotated[int, Query(gt=0, le=1000)] = 100) -> dict[str, Any]:
    point = {"type": "point", "coordinates": [lon, lat]}
    areas = await _search(
        client, size=50, source_excludes=["geometry"],
        query={"bool": {"filter": [{"terms": {"type": AREA_TYPES}},
                                   {"geo_shape": {"geometry": {"shape": point, "relation": "intersects"}}}]}},
    )
    houses = await _search(
        client, size=1, source_excludes=["geometry"],
        query={"bool": {"filter": [{"term": {"type": "house"}},
                                   {"geo_distance": {"distance": f"{radius_m}m",
                                                     "location": {"lat": lat, "lon": lon}}}]}},
        sort=[{"_geo_distance": {"location": {"lat": lat, "lon": lon}, "order": "asc", "unit": "m"}}],
    )
    by_level: dict[str, dict[str, Any]] = {}
    for h in areas:
        doc = _hit(h)
        doc.pop("score", None)
        by_level.setdefault(doc["type"], doc)
    return {
        "hierarchy": [by_level[level] for level in LEVELS if level in by_level],
        "house": _hit(houses[0], distance=True) if houses else None,
    }


@app.get("/v1/nearby", dependencies=[v1], summary="Objects within a radius, nearest first")
async def nearby(
    client: ES,
    lat: Lat,
    lon: Lon,
    radius_m: Annotated[int, Query(gt=0, le=50_000)] = 500,
    type: Annotated[list[EntityType] | None, Query()] = None,
    limit: Annotated[int, Query(ge=1, le=200)] = 20,
) -> list[dict[str, Any]]:
    filters: list[dict[str, Any]] = [{"geo_distance": {"distance": f"{radius_m}m",
                                                        "location": {"lat": lat, "lon": lon}}}]
    if type:
        filters.append({"terms": {"type": type}})
    hits = await _search(
        client, size=limit, source_excludes=["geometry"], query={"bool": {"filter": filters}},
        sort=[{"_geo_distance": {"location": {"lat": lat, "lon": lon}, "order": "asc", "unit": "m"}}],
    )
    return [_hit(h, distance=True) for h in hits]


@app.get("/v1/within", dependencies=[v1], summary="Objects intersecting a bounding box")
async def within_bbox(
    client: ES,
    bbox: Annotated[str, Query(description="min_lon,min_lat,max_lon,max_lat")],
    type: Annotated[list[EntityType] | None, Query()] = None,
    limit: Annotated[int, Query(ge=1, le=1000)] = 100,
    geometry: bool = False,
) -> list[dict[str, Any]]:
    try:
        min_lon, min_lat, max_lon, max_lat = (float(v) for v in bbox.split(","))
    except ValueError:
        raise HTTPException(422, "bbox must be min_lon,min_lat,max_lon,max_lat") from None
    box = {"top_left": {"lat": max_lat, "lon": min_lon}, "bottom_right": {"lat": min_lat, "lon": max_lon}}
    filters: list[dict[str, Any]] = [{"bool": {"should": [
        {"geo_bounding_box": {"geometry": box}}, {"geo_bounding_box": {"location": box}}]}}]
    if type:
        filters.append({"terms": {"type": type}})
    hits = await _search(client, size=limit, query={"bool": {"filter": filters}},
                         **({} if geometry else {"source_excludes": ["geometry"]}))
    return [_hit(h, geometry) for h in hits]
