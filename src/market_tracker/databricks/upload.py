import logging
from pathlib import Path

from databricks.sdk import WorkspaceClient

from market_tracker.common import list_local_files

logger = logging.getLogger(__name__)

DATABRICKS_BASEPATH = "/Volumes/workspace/market_bronze/raw"


def upload_file(
    w: WorkspaceClient,
    local_path: str,
    data_path: str,
    databricks_basepath: str = DATABRICKS_BASEPATH,
):
    local_path = Path(local_path)
    root = Path(f"{data_path}/raw")
    file_path = f"{databricks_basepath}/{local_path.relative_to(root).as_posix()}"
    with open(local_path, "rb") as f:
        w.files.upload(file_path=file_path, contents=f, overwrite=True)
        logger.info(f"SENT {file_path}")


def backfill_bronze(
    data_path: str = "data",
    databricks_basepath: str = DATABRICKS_BASEPATH,
    date: str = "*",
    interval: str = "*",
    ticker: str = "*",
):
    w = WorkspaceClient()

    files = list_local_files(data_path=data_path, date=date, interval=interval, ticker=ticker)
    for p in files:
        upload_file(w, p, data_path, databricks_basepath)


if __name__ == "__main__":
    from dotenv import load_dotenv

    load_dotenv()

    backfill_bronze()
