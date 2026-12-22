import logging
from pathlib import Path

logger = logging.getLogger(__name__)


def list_local_files(
    data_path: str = "data",
    date: str = "*",
    interval: str = "*",
    ticker: str = "*",
):
    root = Path(f"{data_path}/raw")
    pattern = f"intraday/interval={interval}/ticker={ticker}/date={date}.json"
    files = list(root.glob(pattern))
    if not files:
        logger.warning("no local files detected to upload")
        logger.warning(f"root: {root.resolve()}")

    return files
