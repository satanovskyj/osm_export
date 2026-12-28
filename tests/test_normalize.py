import pytest

from geobase.normalize import ABBREVIATIONS, STREET_TYPES, _key, eta, housenumber, split_street_type

NAMES = [
    "вулиця Хрещатик", "вул. Хрещатик", "Хрещатик вул.", "ул. Крещатик", "просп. Перемоги",
    "пр-т Перемоги", "бульв. Тараса Шевченка", "Майдан Незалежності", "пров. Мар'янівський",
    "вул.Велика Васильківська", "1-ша лінія", "«Дарницька» площа", "Ivana Franka St.", "",
]


@pytest.mark.parametrize("s", NAMES)
def test_idempotent(s):
    assert eta(eta(s)) == eta(s)


def test_table_is_unambiguous_and_confluent():
    for full, aliases in STREET_TYPES.items():
        for alias in aliases:
            assert ABBREVIATIONS[_key(alias)] == _key(full), alias
    for target in ABBREVIATIONS.values():
        assert ABBREVIATIONS[target] == target


@pytest.mark.parametrize("a, b", [
    ("вулиця Хрещатик", "вул. Хрещатик"),
    ("вулиця Хрещатик", "ВУЛ ХРЕЩАТИК"),
    ("проспект Перемоги", "пр-т Перемоги"),
    ("бульвар Шевченка", "б-р Шевченка"),
    ("провулок Марʼянівський", "пров. Мар'янівський"),
])
def test_variants_are_equal(a, b):
    assert eta(a) == eta(b)


def test_split_street_type():
    assert split_street_type(eta("Хрещатик вул.")) == ("khreshchatik", "vulitsia")
    assert split_street_type(eta("Майдан")) == ("maidan", "maidan")


@pytest.mark.parametrize("raw, expected", [("22-А", "22a"), ("22 а", "22a"), ("12/3", "12/3")])
def test_housenumber(raw, expected):
    assert housenumber(raw) == expected
