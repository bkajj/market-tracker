# market-tracker

![CI](https://github.com/bkajj/market-tracker/actions/workflows/ci.yaml/badge.svg)

Batch pipeline that ingests intraday stock prices from the [stockdata.org](https://www.stockdata.org/) API and builds daily candles with metrics. Raw files are processed along two paths: a self-hosted one (PostgreSQL + Apache Spark) and a lakehouse one (Delta Lake, bronze/silver/gold) that runs either on Databricks Free Edition or on Azure (ADLS Gen2 + Azure Databricks), chosen by a DAG parameter. Orchestrated with Apache Airflow 3, running in Docker Compose.

**Stack:** Python · Airflow 3 · Spark 4 (PySpark) · Databricks · Delta Lake · Unity Catalog · Azure (ADLS Gen2, Azure Databricks, Entra ID) · PostgreSQL · SQLAlchemy · Docker · pytest · Ruff · GitHub Actions

## Key features

- **Idempotent** - re-running a date doesn't duplicate rows; uploads overwrite, `COPY INTO` tracks loaded files, silver uses `MERGE`, gold and `daily_prices` are fully refreshed
- **Backfills** - each run processes the day given by its `logical_date`
- **Layered data** - raw files, intraday rows and daily candles are kept separately, locally and as a bronze/silver/gold medallion
- **Portable lakehouse** - the same notebooks run on Databricks Free Edition and on Azure Databricks; switching is a config value, not a code change
- **Shared transformations** - the same Spark functions run on the local cluster and in Databricks
- **Identity-based access** - no storage keys; separate identities for Airflow and Databricks, each with the minimum roles it needs
- **Failure isolation** - each ticker is fetched, loaded, uploaded and retried independently, and the local and lakehouse paths don't block each other
- **Tested** - unit tests (including Spark transformations) and linting run on every push

## Contents

- [Architecture](#architecture)
- [How it works](#how-it-works) - DAG tasks, lakehouse target, Spark job, Databricks lakehouse
- [Azure deployment](#azure-deployment) - resources, identities and permissions, design decisions
- [Data issues found along the way](#data-issues-found-along-the-way)
- [Setup](#setup) - local stack, Databricks Free Edition, Azure
- [Usage](#usage) · [Development](#development) · [Project structure](#project-structure)
- [Known limitations and roadmap](#known-limitations-and-roadmap)

## Architecture

**Data flow**

```mermaid
flowchart LR
    API[stockdata.org API] -->|fetch| RAW[("raw JSON files")]

    subgraph local [Self-hosted]
        INTRA[("intraday_prices")] -->|Spark job| DAILY[("daily_prices")]
    end

    subgraph free [Databricks Free Edition]
        FVOL[("raw volume")] -->|COPY INTO| FB[("bronze")] -->|MERGE| FS[("silver")] -->|overwrite| FG[("gold")]
    end

    subgraph azure [Azure]
        ARAW[("ADLS raw container")] -.->|external volume| AB[("bronze")] -->|MERGE| AS[("silver")] -->|overwrite| AG[("gold")]
    end

    RAW -->|load| INTRA
    RAW -->|upload, target = free| FVOL
    RAW -->|upload, target = azure| ARAW
```

On Azure the bronze, silver and gold Delta tables are stored in a separate `lakehouse` container of the same storage account.

**DAG**

```mermaid
flowchart LR
    CHECK[check_trading_day] --> INIT[init_schema] --> FETCH[fetch]
    FETCH --> LOAD[load]
    FETCH --> UPF[upload_to_databricks]
    FETCH --> UPA[upload_to_azure]
    LOAD --> SPARK[compute_daily_prices]
    UPF --> DBX[databricks_medallion]
    UPA --> ADBX[azure_databricks_medallion]
```

Only one lakehouse branch runs per DAG run; the other one is skipped.

**Spark job at runtime**

```mermaid
flowchart LR
    AF["airflow-worker<br/>(Spark driver)"] -->|requests resources| M[spark-master]
    AF -->|sends tasks| W["spark-worker<br/>(executor)"]
    W <-->|JDBC read / write| DB[("PostgreSQL")]
```

## How it works

The `market_tracker` DAG runs daily at 22:00 UTC and processes one trading day per run:

| Task | What it does |
|---|---|
| `check_trading_day` | Skips the run if the NYSE was closed on the target day |
| `init_schema` | Creates the database tables if they don't exist |
| `fetch` | Saves the raw API response to a partitioned JSON file (per ticker, in parallel) |
| `load` | Upserts the file's rows into `intraday_prices` |
| `upload_to_databricks` | Uploads the raw file to a Unity Catalog volume in Databricks Free Edition (target `free`) |
| `upload_to_azure` | Uploads the raw file to the `raw` container in ADLS Gen2 (target `azure`) |
| `compute_daily_prices` | Submits the Spark job to the local cluster |
| `databricks_medallion` | Triggers the Free Edition Databricks Job (bronze → silver → gold) and waits for it to finish |
| `azure_databricks_medallion` | Triggers the same Job in the Azure Databricks workspace |

### Choosing the lakehouse target

The DAG has a `databricks_target` parameter (`free` or `azure`). Its default comes from `dags/pipeline_config.yaml`, and it can be overridden for a single manual run in the Airflow "Trigger DAG" form.

Each upload task checks the parameter and raises `AirflowSkipException` when it isn't its target. The skipped upload then skips its Databricks Job through the default `all_success` trigger rule. The decision is made inside the tasks rather than with `@task.branch`, which didn't reliably skip mapped task instances in this setup.

### Spark job

| Step | Function | What it does |
|---|---|---|
| Read | `read_prices` | Loads `intraday_prices` over JDBC |
| Aggregate | `aggregate_daily` | Builds one candle per ticker and day: first `open`, max `high`, min `low`, last `close`, summed `volume`. Extended-hours bars are excluded |
| Enrich | `add_daily_metrics` | Adds `prev_close`, `daily_return` and `ma_7` (7-row moving average) with window functions |
| Write | `write_daily_prices` | Truncates `daily_prices` and writes the full result |

Airflow submits the job with `SparkSubmitOperator` to a Spark standalone cluster running in Compose. The driver only plans the job and coordinates the executor. Data moves between the executor and the database and never passes through the Airflow container.

At this data volume plain SQL would be enough. Spark is used here to practise the tool on a realistic pipeline.

### Databricks lakehouse

The same three notebooks run in both workspaces as a Databricks Job. Each layer is a Delta table in its own schema, and the schema names are the same in both environments, so the notebooks only need the catalog name: the Job passes a `catalog` parameter (`workspace` on Free Edition, `market_tracker` on Azure) and the notebooks start with `USE CATALOG`.

| Layer | Table | Notebook | What it does |
|---|---|---|---|
| Bronze | `bronze.intraday_responses` | `01_bronze` (SQL) | One row per raw API response, unchanged, plus ingestion metadata (`loaded_at`, `file_modified_at`, `source_path`). Loaded with `COPY INTO` from `/Volumes/<catalog>/bronze/raw`, so re-runs skip files that were already loaded |
| Silver | `silver.intraday_candles` | `02_silver` (SQL) | One row per candle: nested array exploded, columns typed and renamed, timestamps converted to UTC, duplicates removed (latest file wins). Loaded with a conditional `MERGE` that only updates rows whose values changed |
| Gold | `gold.daily_prices` | `03_gold` (PySpark) | Daily candles and metrics, one row per `(ticker, source_interval, date)`. Reuses `aggregate_daily` and `add_daily_metrics` from `market_tracker.spark.transformations`, so both paths share the same tested logic. Fully recomputed on every run, because metrics depend on previous days |

The Jobs run the notebooks straight from this repository (Git source), so they always execute versioned code.

## Azure deployment

| Resource | Purpose |
|---|---|
| Storage account (ADLS Gen2, hierarchical namespace, LRS) | `raw` container for raw API files, `lakehouse` container for Delta tables (`bronze/`, `silver/`, `gold/`) |
| Azure Databricks workspace (Premium, serverless) | Runs the medallion Job |
| Access Connector for Azure Databricks | Managed identity Databricks uses to reach the storage account |
| Unity Catalog | Storage credential, external locations for `raw` and `lakehouse`, catalog `market_tracker` with its managed location in `lakehouse`, external volume `bronze.raw` on the `raw` container |

All resources are in one resource group in North Europe. Nothing uses storage account keys or personal tokens: every component authenticates with its own Entra ID identity.

**Identities and permissions**

| Identity | Used by | Permissions |
|---|---|---|
| `sp-market-tracker-airflow` (service principal) | Airflow | Storage Blob Data Contributor on the `raw` container only; added to the Databricks workspace with workspace access and **Can Manage Run** on the Job |
| `ac-market-tracker` (managed identity of the Access Connector) | Databricks | Storage Blob Data **Reader** on `raw`, Storage Blob Data Contributor on `lakehouse`, Storage Blob Delegator on the storage account |

**Design decisions**

- **Raw is read-only for Databricks** - only Airflow can write raw files, so a bug in a notebook can't overwrite or delete the source data that every layer is rebuilt from
- **Least privilege per identity** - roles are scoped to containers rather than the whole account. Storage Blob Delegator is the one account-level role: Databricks accesses files with short-lived SAS tokens signed by a user delegation key, and generating that key is an account-level permission that grants no data access by itself
- **Serverless workspace** - no idle infrastructure (a classic workspace with secure cluster connectivity adds a NAT gateway that is billed even when nothing runs), and no dependence on the low vCPU quota of a free subscription
- **Separate lakehouse container** - the managed location of the catalog keeps Delta tables in my own storage instead of Databricks' default storage, with one sub-path per layer
- **LRS redundancy** - raw files are also kept locally, so zone or geo redundancy isn't needed for this project
- **Region** - Azure Databricks isn't available in Poland Central, and West Europe wasn't accepting new resources for this subscription, so everything runs in North Europe

## Data issues found along the way

Building the silver layer and checking it against bronze surfaced several problems with the source data:

- **Wrong time zone** - the API marks timestamps as UTC (`...Z`), but session hours (09:30-16:00 for minute bars) show they are New York time. Silver parses them as local time and converts `America/New_York` to UTC, which also handles daylight saving time
- **Duplicated candles** - the same candle appeared in up to 12 files (about 63k candles in bronze, 16k unique). In PostgreSQL this was silently hidden by `ON CONFLICT DO NOTHING`; uniqueness checks in silver exposed it
- **Wrong date range** - for some requests the API returned data from a different period than requested (visible in the response's `meta.date_from` / `meta.date_to`), so files named after one date contained another
- **Empty responses** - some weekday responses contain no candles; bronze keeps them, silver drops them naturally
- **Shorter minute history** - minute bars cover far fewer days than hourly bars, so gold computes daily candles per source interval instead of mixing them

## Setup

Requires Docker with at least 4 GB of memory and a free API key from [stockdata.org](https://www.stockdata.org/).

1. Create `.env` from `.env.example` and fill in `STOCKDATA_API_TOKEN` and `FERNET_KEY`. Generate the key with:
   ```bash
   python -c "import base64, os; print(base64.urlsafe_b64encode(os.urandom(32)).decode())"
   ```
2. Set tickers, interval and `databricks_target` in `dags/pipeline_config.yaml`.
3. Start the stack:
   ```bash
   docker compose build
   docker compose up airflow-init
   docker compose up -d
   ```
4. Open the Airflow UI at <http://localhost:8080> (login `airflow` / `airflow`) and unpause the `market_tracker` DAG.

The Spark master UI is at <http://localhost:8081> and the market database at `localhost:5433`.

### Databricks Free Edition (optional)

Works on [Databricks Free Edition](https://www.databricks.com/learn/free-edition).

1. Run `databricks/setup.sql` in the SQL editor to create the `bronze`, `silver` and `gold` schemas and the raw volume.
2. Create a Job with three notebook tasks (`01_bronze` → `02_silver` → `03_gold`) from `databricks/notebooks/`, using this repository as the Git source, with the Job parameter `catalog = workspace`.
3. Add to `.env`: `DATABRICKS_HOST`, `DATABRICKS_TOKEN` (personal access token) and `DATABRICKS_MEDALLION_JOB_ID`, then recreate the containers.
4. Upload existing raw files once:
   ```bash
   python -m market_tracker.databricks.upload
   ```

### Azure (optional)

1. Create the storage account (ADLS Gen2) with `raw` and `lakehouse` containers, a Premium serverless Azure Databricks workspace and an Access Connector, and assign the roles listed in [Azure deployment](#azure-deployment).
2. Register the `sp-market-tracker-airflow` app in Entra ID, give it a client secret, add it to the Databricks workspace and grant it **Can Manage Run** on the Job.
3. In Unity Catalog, create the storage credential, external locations for both containers, the `market_tracker` catalog (managed location in `lakehouse`) with `bronze`, `silver` and `gold` schemas, and an external volume `bronze.raw` on the `raw` container.
4. Create the same Job as on Free Edition, with `catalog = market_tracker`.
5. Add to `.env`: `AZURE_ADLS_URL`, `AZURE_TENANT_ID`, `AZURE_CLIENT_ID`, `AZURE_CLIENT_SECRET`, `AZURE_DATABRICKS_HOST` and `AZURE_DATABRICKS_MEDALLION_JOB_ID`, then recreate the containers. Airflow uses the service principal both for uploads (`DefaultAzureCredential`) and for the `databricks_azure` connection.
6. Upload existing raw files once with `backfill_adls_raw()` from `market_tracker.azure.upload`.

## Usage

```bash
# Run the DAG for a single date
docker compose exec airflow-scheduler airflow dags test market_tracker 2026-09-29

# Backfill a date range
docker compose exec airflow-scheduler airflow backfill create --dag-id market_tracker --from-date 2026-09-01 --to-date 2026-09-30
```

The target day is the run date minus `API_DELAY_DAYS` (4), so pick run dates accordingly. To run once against the other lakehouse, trigger the DAG manually and change `databricks_target` in the form.

## Development

```bash
python -m venv venv
venv\Scripts\activate        # Windows
# source venv/bin/activate   # Linux/Mac
pip install -r requirements-dev.txt
pip install -e .
pre-commit install

pytest
ruff check .
```

Spark tests need Java 17 or 21. Tests use no database or network access. Databricks notebooks are excluded from Ruff.

## Project structure

```
dags/                       # DAG definition and pipeline config
databricks/
├── setup.sql               # Unity Catalog schemas and raw volume (Free Edition)
└── notebooks/              # 01_bronze, 02_silver, 03_gold (parameterised by catalog)
src/market_tracker/
├── fetch.py                # API client, writes raw files
├── load.py                 # loads raw files into PostgreSQL
├── trading_calendar.py     # NYSE trading day check
├── common.py               # finding local raw files, shared by the uploaders
├── databricks/upload.py    # uploads raw files to the Databricks volume
├── azure/upload.py         # uploads raw files to ADLS Gen2
├── db/                     # engine, models, schema
└── spark/
    ├── session.py          # SparkSession builder
    ├── postgres.py         # JDBC read and write
    ├── transformations.py  # daily aggregation and metrics (shared with Databricks)
    └── jobs/daily_prices.py
tests/
```

## Known limitations and roadmap

- Missing trading days make `daily_return` and the moving average span a longer period
- `fetch` doesn't yet check that the returned range (`meta`) matches the requested day
- A day with no data fails `load` and blocks the local Spark job (the lakehouse path still runs)
- `daily_prices` and gold are fully recomputed instead of updated incrementally
- The Databricks Jobs and the Azure resources are set up by hand, not in code; the Jobs run as their owner, while Airflow only triggers them
- Secrets live in a git-ignored `.env`; in production they would move to Azure Key Vault (Airflow secrets backend and a Key Vault-backed Databricks secret scope)
- Planned: range validation in ingestion, data quality checks, Databricks Asset Bundles, Terraform for the Azure resources, Key Vault, dbt transformations