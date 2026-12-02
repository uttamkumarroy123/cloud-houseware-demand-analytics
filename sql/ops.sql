-- Exported from BigQuery and ordered so the file runs top to bottom:
-- tables first, then the view.

-- load_audit
CREATE TABLE `cloud-powered-houseware.ops.load_audit`
(
  source_file STRING,
  rows_loaded INT64,
  loaded_at TIMESTAMP
);

-- alerts
CREATE TABLE `cloud-powered-houseware.ops.alerts`
(
  alert_ts TIMESTAMP,
  category STRING,
  week DATE,
  units INT64,
  units_lo FLOAT64,
  units_hi FLOAT64
);

-- refresh_log
CREATE TABLE `cloud-powered-houseware.ops.refresh_log`
(
  run_ts TIMESTAMP,
  finished_ts TIMESTAMP,
  status STRING,
  message STRING
);

-- dq_results
CREATE TABLE `cloud-powered-houseware.ops.dq_results`
(
  run_ts TIMESTAMP,
  check_name STRING,
  failed_rows INT64,
  status STRING
);

-- v_dq_latest
CREATE VIEW `cloud-powered-houseware.ops.v_dq_latest`
AS SELECT * FROM ops.dq_results
WHERE TRUE
QUALIFY run_ts = MAX(run_ts) OVER ();
