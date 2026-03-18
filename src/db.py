from psycopg2 import connect, sql
from psycopg2.extensions import connection
from .config import Config
import os

conn : connection | None = None

config_path = os.path.join(os.path.dirname(__file__), "../config.toml")
conf = Config().load_from_file(config_path)

def get_connect() -> connection:
    global conn
    if conn is None:
        conn = connect(
            host=conf.host,
            port=conf.port,
            user=conf.user,
            password=conf.password,
            dbname=conf.dbname
        )
    return conn

def connect_available() -> bool:
    global conn
    return conn is not None