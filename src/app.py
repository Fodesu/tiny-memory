from fastapi import FastAPI
import os

from .config import Config
from .db import get_connect

app = FastAPI()

config_path = os.path.join(os.path.dirname(__file__), "../config.toml")
conf = Config().load_from_file(config_path)

@app.get("/")
def read_root():
    return {"message": "Hello from tiny-memory!", "config": str(conf)}

@app.get("/test-db")
def test_db():
    conn = get_connect()
    with conn.cursor() as cur:
        cur.execute("SELECT version();")
        version = cur.fetchone()
    return {"db_version": version}