"""Name normalization η = η_case ∘ η_abbrev ∘ η_diacritics ∘ η_transliterate (paper, Def. 3).

η is idempotent as long as the abbreviation table is confluent (Proposition 1);
both properties are checked in tests.
"""

import re
import unicodedata

from unidecode import unidecode

STREET_TYPES = {
    "вулиця": ["вул", "ул", "улица"],
    "провулок": ["пров", "пров-к", "пер", "переулок"],
    "проспект": ["просп", "пр-т", "пр-кт", "пр"],
    "бульвар": ["бул", "бульв", "б-р"],
    "площа": ["пл", "площадь"],
    "шосе": ["ш", "шоссе"],
    "набережна": ["наб", "набережная"],
    "проїзд": ["пр-д", "проезд"],
    "узвіз": ["узв"],
    "спуск": ["сп"],
    "тупик": ["туп"],
    "алея": ["ал", "аллея"],
    "майдан": [],
    "дорога": ["дор"],
    "лінія": ["лін", "линия"],
    "квартал": ["кв-л"],
    "мікрорайон": ["мкр", "мкрн", "м-н", "микрорайон"],
    "тракт": [],
    "острів": ["о-в"],
}

_QUOTES = re.compile(r"['’ʼ`´‘ʹ\"«»“”„]")
_TOKEN = re.compile(r"[0-9a-z]+(?:-[0-9a-z]+)*", re.IGNORECASE)


def _key(word: str) -> str:
    return _QUOTES.sub("", unidecode(word)).lower()


ABBREVIATIONS = {_key(alias): _key(full) for full, aliases in STREET_TYPES.items() for alias in [full, *aliases]}
CANONICAL_TYPES = frozenset(ABBREVIATIONS.values())


def eta(s: str) -> str:
    s = unidecode(s)
    s = "".join(c for c in unicodedata.normalize("NFKD", s) if not unicodedata.combining(c))
    s = " ".join(ABBREVIATIONS.get(t.lower(), t) for t in _TOKEN.findall(_QUOTES.sub("", s)))
    return s.lower()


def split_street_type(norm: str) -> tuple[str, str | None]:
    tokens = norm.split()
    street_type = next((t for t in tokens if t in CANONICAL_TYPES), None)
    if street_type is None or len(tokens) == 1:
        return norm, street_type
    tokens.remove(street_type)
    return " ".join(tokens), street_type


def housenumber(raw: str) -> str:
    return re.sub(r"[\s\-]+", "", unidecode(raw).lower())
