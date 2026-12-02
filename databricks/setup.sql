CREATE SCHEMA IF NOT EXISTS workspace.bronze
    COMMENT 'unprocessed stock data from StockData API';
CREATE VOLUME IF NOT EXISTS workspace.bronze.raw
    COMMENT 'raw JSON responses partitioned by interval and ticker, one file per date';

CREATE SCHEMA IF NOT EXISTS workspace.silver
    COMMENT 'flattened, deduplicated and typed intraday data';

CREATE SCHEMA IF NOT EXISTS workspace.gold
    COMMENT 'aggregated daily OHLCV with additional metrics';