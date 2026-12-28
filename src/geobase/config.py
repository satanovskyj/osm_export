from functools import lru_cache
from pathlib import Path

from pydantic import SecretStr
from pydantic_settings import BaseSettings


class Settings(BaseSettings):
    postgres_host: str = "db"
    postgres_port: int = 5432
    postgres_db: str = "osm"
    postgres_user: str = "osm"
    postgres_password: SecretStr = SecretStr("")

    elastic_url: str = "http://elasticsearch:9200"
    elastic_user: str = "elastic"
    elastic_password: SecretStr = SecretStr("")
    es_index: str = "geo"

    region_level: int = 4
    district_level: int = 6
    city_level: int = 9
    city_district_level: int = 10
    microdistrict_places: str = "suburb"
    place_radius_m: int = 3000

    data_dir: Path = Path("/data")
    api_key: SecretStr = SecretStr("")

    def sql_settings(self) -> dict[str, str]:
        keys = ("region_level", "district_level", "city_level", "city_district_level",
                "microdistrict_places", "place_radius_m")
        return {f"geo.{k}": str(getattr(self, k)) for k in keys}


@lru_cache
def get_settings() -> Settings:
    return Settings()
