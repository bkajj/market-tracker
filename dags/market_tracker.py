import os
from datetime import timedelta
from pathlib import Path

import pendulum
import yaml
from airflow.exceptions import AirflowSkipException
from airflow.providers.apache.spark.operators.spark_submit import SparkSubmitOperator
from airflow.providers.databricks.operators.databricks import DatabricksRunNowOperator
from airflow.sdk import Param, dag, task, task_group

API_DELAY_DAYS = 4


def _load_config() -> dict:
    config_path = Path(__file__).parent / "pipeline_config.yaml"
    with open(config_path) as f:
        return yaml.safe_load(f)


CONFIG = _load_config()
TICKERS = CONFIG["tickers"]
INTERVAL = CONFIG["interval"]
DATABRICKS_TARGET = CONFIG["databricks_target"]


@dag(
    dag_id="market_tracker",
    schedule="0 22 * * *",  # everyday at 22:00 UTC, check_trading_day skips closed days
    start_date=pendulum.datetime(2026, 9, 1, tz="UTC"),
    catchup=False,
    max_active_runs=1,
    default_args={
        "retries": 3,
        "retry_delay": timedelta(minutes=5),
    },
    tags=["market-tracker"],
    params={"databricks_target": Param(DATABRICKS_TARGET, enum=["free", "azure"])},
)
def market_tracker():

    @task.short_circuit
    def check_trading_day(logical_date=None) -> bool:
        from market_tracker.trading_calendar import is_trading_day, target_day

        day = target_day(logical_date, API_DELAY_DAYS)
        print(f"Target day: {day}")
        return is_trading_day(day)

    @task
    def init_schema():
        from market_tracker.db.engine import create_engine_and_session
        from market_tracker.db.schema import init_db

        engine, _ = create_engine_and_session()
        init_db(engine)
        engine.dispose()

    @task
    def fetch(ticker: str, logical_date=None) -> str:
        from market_tracker.fetch import fetch_to_file
        from market_tracker.trading_calendar import target_day

        path = fetch_to_file(
            ticker=ticker,
            interval=INTERVAL,
            date=target_day(logical_date, API_DELAY_DAYS),
            data_path=os.environ["DATA_DIR"],
        )
        return str(path)

    @task
    def load(path: str):
        from market_tracker.db.engine import create_engine_and_session
        from market_tracker.load import load_to_db

        engine, Session = create_engine_and_session()
        load_to_db(path=path, interval=INTERVAL, Session=Session)
        engine.dispose()

    @task
    def upload_to_databricks(path: str, params=None):
        if params["databricks_target"] != "free":
            raise AirflowSkipException(f"databricks_target is {params['databricks_target']!r}")

        from databricks.sdk import WorkspaceClient

        from market_tracker.databricks.upload import upload_file

        upload_file(w=WorkspaceClient(), local_path=path, data_path=os.environ["DATA_DIR"])

    @task
    def upload_to_azure(path: str, params=None):
        if params["databricks_target"] != "azure":
            raise AirflowSkipException(f"databricks_target is {params['databricks_target']!r}")

        from market_tracker.azure.upload import create_adls_client, upload_to_adls

        upload_to_adls(create_adls_client(), local_path=path, data_path=os.environ["DATA_DIR"])

    compute_daily_prices = SparkSubmitOperator(
        task_id="compute_daily_prices",
        application="/opt/airflow/src/market_tracker/spark/jobs/daily_prices.py",
        conn_id="spark_default",
        packages="org.postgresql:postgresql:42.7.13",
    )

    databricks_medallion = DatabricksRunNowOperator(
        task_id="databricks_medallion", job_id=os.environ["DATABRICKS_MEDALLION_JOB_ID"]
    )

    azure_medallion = DatabricksRunNowOperator(
        task_id="azure_databricks_medallion",
        databricks_conn_id="databricks_azure",
        job_id=os.environ["AZURE_DATABRICKS_MEDALLION_JOB_ID"],
    )

    @task_group
    def process_ticker(ticker: str):
        path = fetch(ticker)
        loaded = load(path)
        uploaded_databricks = upload_to_databricks(path)
        uploaded_azure = upload_to_azure(path)

        loaded >> compute_daily_prices
        uploaded_databricks >> databricks_medallion
        uploaded_azure >> azure_medallion

    (check_trading_day() >> init_schema() >> process_ticker.expand(ticker=TICKERS))


market_tracker()
