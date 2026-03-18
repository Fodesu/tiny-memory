from pydantic import Field
from pydantic_settings import BaseSettings, SettingsConfigDict

import tomllib


class Config(BaseSettings):
    host: str = Field(default="localhost")
    port: int = Field(default=5432)
    user: str = Field(default="postgres")
    password: str = Field(default="password")
    dbname: str = "tiny-memory"

    model_config = SettingsConfigDict(env_file=".env")

    @classmethod
    def load_from_file(cls, path: str):
        with open(path, "rb") as f:
            data = tomllib.load(f)
        return cls(**data)
