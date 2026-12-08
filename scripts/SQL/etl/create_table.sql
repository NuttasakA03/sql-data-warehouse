CREATE TABLE etl.watermark (
	table_name NVARCHAR(500) PRIMARY KEY,
	last_load DATETIME2 NOT NULL
)

CREATE TABLE etl.load_log (
  source_file NVARCHAR(500) PRIMARY KEY
)

CREATE TABLE etl.dq_results (
    id INT IDENTITY(1, 1) PRIMARY KEY,
    table_name NVARCHAR(500),
    bronze_row BIGINT,
    silver_inserted BIGINT,
    quarantine_rows BIGINT,
    duplicates_dropped BIGINT,
    unchanged_skip BIGINT,
    status NVARCHAR(10),
    run_time DATETIME2 DEFAULT GETDATE()
)
