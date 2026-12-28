from geobase.es import _document, search_query


def _row(**kw):
    row = dict(type="house", id="w1", name="Хрещатик вулиця", name_en=None, aliases=None, kind="yes",
               housenumber="22-А", postcode="01001", population=None, geom_source="osm",
               parent_type="street", parent_id="s1", region_id="r1", district_id=None, city_id="r2",
               city_district_id="r3", microdistrict_id=None, street_id="s1", lon=30.5, lat=50.4,
               geometry='{"type":"Point","coordinates":[30.5,50.4]}')
    row.update(kw)
    return row


def test_house_document_keeps_tree():
    names = {("region", "r1"): "Київ", ("city", "r2"): "Київ", ("city_district", "r3"): "Печерський район",
             ("street", "s1"): "вулиця Хрещатик"}
    doc = _document(_row(), names)
    assert doc["name"] == "вулиця Хрещатик 22-А"
    assert doc["label"] == "вулиця Хрещатик 22-А, Печерський район, Київ"
    assert doc["name_norm"] == "vulitsia khreshchatik 22-a"
    assert doc["housenumber"] == "22a"
    assert doc["parent"] == {"type": "street", "id": "s1"}
    assert doc["ancestor_keys"] == ["region:r1", "city:r2", "city_district:r3", "street:s1"]
    assert doc["ancestors"]["city_district"] == {"id": "r3", "name": "Печерський район"}


def test_query_uses_normalized_text():
    query = search_query("вул. Хрещатик 22", ["house"], "city:r2", None, None)
    bool_ = query["function_score"]["query"]["bool"]
    text = bool_["must"]["bool"]["should"]
    assert text[0]["match"]["label_norm"]["query"] == "vulitsia khreshchatik 22"
    assert text[-1]["bool"]["must"]["match"]["name_norm"]["query"] == "vulitsia khreshchatik"
    assert bool_["should"] == [{"term": {"housenumber": {"value": "22", "boost": 3}}}]  # never matches alone
    assert {"term": {"ancestor_keys": "city:r2"}} in bool_["filter"]
