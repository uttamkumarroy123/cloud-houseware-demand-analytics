-- Exported from BigQuery and ordered so the file runs top to bottom:
-- tables first, then views, then the refresh procedure.

-- forecast_python
CREATE TABLE `cloud-powered-houseware.analytics.forecast_python`
(
  week DATE,
  category STRING,
  units_fc FLOAT64,
  model STRING
);

-- backtest_results
CREATE TABLE `cloud-powered-houseware.analytics.backtest_results`
(
  category STRING,
  naive_mae FLOAT64,
  arima_mae FLOAT64,
  naive_mape_pct FLOAT64,
  arima_mape_pct FLOAT64,
  winner STRING
);

-- forecast_top_products
CREATE TABLE `cloud-powered-houseware.analytics.forecast_top_products`
(
  stock_code STRING,
  description STRING,
  category STRING,
  week DATE,
  units_fc FLOAT64
);

-- model_comparison
CREATE TABLE `cloud-powered-houseware.analytics.model_comparison`
(
  category STRING,
  naive_mape_pct FLOAT64,
  arima_mape_pct FLOAT64,
  python_mape_pct FLOAT64,
  best_model STRING
);

-- backtest_python
CREATE TABLE `cloud-powered-houseware.analytics.backtest_python`
(
  week DATE,
  category STRING,
  actual FLOAT64,
  forecast FLOAT64,
  model STRING
);

-- fact_houseware_daily
CREATE TABLE `cloud-powered-houseware.analytics.fact_houseware_daily`
(
  sales_date DATE,
  stock_code STRING,
  description STRING,
  category STRING,
  market STRING,
  country STRING,
  gross_units INT64,
  returned_units INT64,
  net_units INT64,
  gross_sales NUMERIC,
  net_sales NUMERIC,
  orders INT64,
  customers INT64
)
PARTITION BY sales_date;

-- forecast_houseware
CREATE TABLE `cloud-powered-houseware.analytics.forecast_houseware`
(
  week DATE,
  category STRING,
  units_fc FLOAT64,
  units_lo FLOAT64,
  units_hi FLOAT64,
  avg_price NUMERIC,
  sales_fc FLOAT64,
  sales_lo FLOAT64,
  sales_hi FLOAT64,
  model_run_ts TIMESTAMP
);

-- forecast_explained
CREATE TABLE `cloud-powered-houseware.analytics.forecast_explained`
(
  category STRING,
  week DATE,
  time_series_type STRING,
  units FLOAT64,
  trend FLOAT64,
  holiday_effect FLOAT64,
  spikes_and_dips FLOAT64,
  step_changes FLOAT64,
  residual FLOAT64,
  lower_90 FLOAT64,
  upper_90 FLOAT64
);

-- inventory_signals
CREATE TABLE `cloud-powered-houseware.analytics.inventory_signals`
(
  stock_code STRING,
  description STRING,
  category STRING,
  annual_net_sales NUMERIC,
  annual_net_units INT64,
  avg_weekly_before FLOAT64,
  avg_weekly_recent FLOAT64,
  sd_weekly FLOAT64,
  weeks_with_sales INT64,
  safety_stock FLOAT64,
  reorder_point FLOAT64,
  abc_class STRING,
  signal STRING
);

-- v_houseware_lines
CREATE VIEW `cloud-powered-houseware.analytics.v_houseware_lines`
AS SELECT
  s.invoice_no,
  TO_HEX(SHA256(s.customer_id))             AS customer_key,   -- anonymous, still countable
  s.invoice_ts,
  DATE(s.invoice_ts)                        AS sales_date,
  FORMAT_DATETIME('%a', s.invoice_ts)       AS weekday,
  EXTRACT(DAYOFWEEK FROM s.invoice_ts)      AS weekday_num,
  EXTRACT(HOUR FROM s.invoice_ts)           AS hour,
  s.stock_code, p.description, p.category,
  s.market, s.country,
  CASE s.country
    WHEN 'EIRE' THEN 'Ireland'
    WHEN 'RSA'  THEN 'South Africa'
    WHEN 'USA'  THEN 'United States'
    WHEN 'European Community' THEN NULL
    WHEN 'Unspecified'        THEN NULL
    ELSE s.country
  END                                       AS country_geo,
  s.quantity, s.line_sales, s.is_cancellation
FROM curated.sales_lines s
JOIN curated.dim_product_category p USING (stock_code)
WHERE p.category != 'Non-houseware';

-- v_houseware_weekly
CREATE VIEW `cloud-powered-houseware.analytics.v_houseware_weekly`
AS SELECT
  DATE_TRUNC(sales_date, WEEK(MONDAY)) AS week,
  category,
  SUM(net_units) AS units,
  SUM(net_sales) AS sales
FROM analytics.fact_houseware_daily
WHERE sales_date < '2011-12-05'     -- drop the last, partial week (Dec 5–9, 2011)
GROUP BY 1, 2;

-- v_forecast_vs_actual
CREATE VIEW `cloud-powered-houseware.analytics.v_forecast_vs_actual`
AS SELECT
  week, category,
  'actual'                    AS series,
  CAST(units AS FLOAT64)      AS actual_units,
  CAST(NULL AS FLOAT64)       AS units_fc,
  CAST(NULL AS FLOAT64)       AS units_lo,
  CAST(NULL AS FLOAT64)       AS units_hi,
  CAST(sales AS FLOAT64)      AS actual_sales,
  CAST(NULL AS FLOAT64)       AS sales_fc
FROM analytics.v_houseware_weekly
UNION ALL
SELECT
  week, category,
  'forecast',
  NULL,
  units_fc, units_lo, units_hi,
  NULL,
  sales_fc
FROM analytics.forecast_houseware;

-- sp_refresh_all
CREATE PROCEDURE `cloud-powered-houseware`.analytics.sp_refresh_all()
BEGIN
  DECLARE started TIMESTAMP DEFAULT CURRENT_TIMESTAMP();

  CREATE TABLE IF NOT EXISTS ops.refresh_log (
    run_ts TIMESTAMP, finished_ts TIMESTAMP, status STRING, message STRING);

  BEGIN
    -- ===== 3.1 Clean, deduplicate, flag returns =====
    CREATE OR REPLACE TABLE curated.sales_lines
    PARTITION BY DATE(invoice_ts)
    CLUSTER BY stock_code, country AS
    WITH dedup AS (
      SELECT DISTINCT InvoiceNo, StockCode, Description, Quantity,
             InvoiceDate, UnitPrice, CustomerID, Country
      FROM raw.online_retail
    )
    SELECT
      InvoiceNo AS invoice_no,
      UPPER(TRIM(StockCode)) AS stock_code,
      UPPER(TRIM(Description)) AS description,
      Quantity AS quantity,
      InvoiceDate AS invoice_ts,
      UnitPrice AS unit_price,
      NULLIF(CustomerID, '') AS customer_id,
      Country AS country,
      IF(Country = 'United Kingdom', 'UK', 'Rest of World') AS market,
      STARTS_WITH(InvoiceNo, 'C') AS is_cancellation,
      Quantity < 0 AS is_return,
      Quantity * UnitPrice AS line_sales
    FROM dedup
    WHERE Description IS NOT NULL
      AND UnitPrice > 0
      AND NOT REGEXP_CONTAINS(UPPER(StockCode),
          r'^(POST|DOT|M|C2|D|S|B|PADS|CRUK|AMAZONFEE|BANK CHARGES|GIFT_.*|DCGS.*)$');

    -- ===== 3.2 Product dimension + houseware category =====
    CREATE OR REPLACE TABLE curated.dim_product AS
    SELECT stock_code,
           ARRAY_AGG(description ORDER BY n DESC, description LIMIT 1)[OFFSET(0)] AS description
    FROM (SELECT stock_code, description, COUNT(*) AS n
          FROM curated.sales_lines GROUP BY stock_code, description)
    GROUP BY stock_code;

    CREATE OR REPLACE TABLE curated.dim_product_category AS
    SELECT stock_code, description,
      CASE
        WHEN REGEXP_CONTAINS(description, r'\b(CUSHION|DOORMAT|TEA TOWEL|THROW|BLANKET|HOT WATER BOTTLE|APRON)\b')
          THEN 'Home Textiles'
        WHEN REGEXP_CONTAINS(description, r'\b(MUG|CUP|SAUCER|PLATE|BOWL|TEAPOT|CAKE STAND|CAKE TIN|BAKING|CUTLERY|SPOON|DISH|JUG|LUNCH BOX|BOTTLE|TRAY|COASTER|NAPKIN|KITCHEN)\b')
          THEN 'Kitchen & Dining'
        WHEN REGEXP_CONTAINS(description, r'\b(STORAGE|BASKET|BOX|JAR|TIN|HOOK|HANGER|DRAWER|ORGANISER)\b')
          THEN 'Storage & Organisation'
        WHEN REGEXP_CONTAINS(description, r'\b(CANDLE|T-LIGHT|LANTERN|LAMP|LIGHT HOLDER)\b')
          THEN 'Lighting & Candles'
        WHEN REGEXP_CONTAINS(description, r'\b(FRAME|CLOCK|MIRROR|VASE|WALL ART|ORNAMENT)\b')
          THEN 'Home Décor'
        ELSE 'Non-houseware'
      END AS category
    FROM curated.dim_product;

    CREATE TABLE IF NOT EXISTS curated.category_override (stock_code STRING, category STRING);
    UPDATE curated.dim_product_category p
    SET category = o.category
    FROM curated.category_override o
    WHERE p.stock_code = o.stock_code;

    -- ===== 3.3 Houseware daily facts (weekly view updates itself) =====
    CREATE OR REPLACE TABLE analytics.fact_houseware_daily
    PARTITION BY sales_date AS
    SELECT
      DATE(s.invoice_ts) AS sales_date, s.stock_code, p.description, p.category,
      s.market, s.country,
      SUM(IF(NOT s.is_cancellation AND s.quantity > 0, s.quantity, 0))   AS gross_units,
      SUM(IF(s.is_cancellation OR s.quantity < 0, -s.quantity, 0))       AS returned_units,
      SUM(s.quantity)                                                    AS net_units,
      SUM(IF(NOT s.is_cancellation AND s.quantity > 0, s.line_sales, 0)) AS gross_sales,
      SUM(s.line_sales)                                                  AS net_sales,
      COUNT(DISTINCT s.invoice_no)                                       AS orders,
      COUNT(DISTINCT s.customer_id)                                      AS customers
    FROM curated.sales_lines s
    JOIN curated.dim_product_category p USING (stock_code)
    WHERE p.category != 'Non-houseware'
    GROUP BY 1, 2, 3, 4, 5, 6;

    -- ===== 3.4 Data-quality checks =====
    CREATE TABLE IF NOT EXISTS ops.dq_results (
      run_ts TIMESTAMP, check_name STRING, failed_rows INT64, status STRING);

    INSERT INTO ops.dq_results
    SELECT CURRENT_TIMESTAMP(), check_name, failed_rows,
           IF(failed_rows = 0, 'PASS', 'WARN')
    FROM (
      SELECT 'null_description' AS check_name, COUNTIF(Description IS NULL) AS failed_rows FROM raw.online_retail
      UNION ALL SELECT 'non_positive_price',  COUNTIF(UnitPrice <= 0) FROM raw.online_retail
      UNION ALL SELECT 'missing_customer_id', COUNTIF(CustomerID IS NULL) FROM raw.online_retail
      UNION ALL SELECT 'future_dates',        COUNTIF(InvoiceDate > CURRENT_DATETIME()) FROM raw.online_retail
      UNION ALL SELECT 'duplicate_rows',
        (SELECT COUNT(*) FROM raw.online_retail)
        - (SELECT COUNT(*) FROM (SELECT DISTINCT * EXCEPT (source_file, ingested_at) FROM raw.online_retail))
    );

    ASSERT (SELECT COUNT(*) FROM curated.sales_lines) > 400000
      AS 'Curated row count too low';
    ASSERT NOT EXISTS (SELECT 1 FROM curated.sales_lines WHERE unit_price <= 0)
      AS 'Bad prices leaked into curated';

    -- ===== 4.2 Retrain the final forecasting model =====
    CREATE OR REPLACE MODEL analytics.arima_houseware_weekly
    OPTIONS (model_type = 'ARIMA_PLUS', time_series_timestamp_col = 'week',
             time_series_data_col = 'units', time_series_id_col = 'category',
             data_frequency = 'WEEKLY', holiday_region = 'GB',
             clean_spikes_and_dips = TRUE, decompose_time_series = TRUE) AS
    SELECT week, category, units FROM analytics.v_houseware_weekly;

    CREATE OR REPLACE TABLE analytics.forecast_explained AS
    SELECT category, DATE(time_series_timestamp) AS week, time_series_type,
           time_series_data AS units, ROUND(trend, 0) AS trend,
           ROUND(holiday_effect, 0) AS holiday_effect,
           ROUND(spikes_and_dips, 0) AS spikes_and_dips,
           ROUND(step_changes, 0) AS step_changes, ROUND(residual, 0) AS residual,
           ROUND(prediction_interval_lower_bound, 0) AS lower_90,
           ROUND(prediction_interval_upper_bound, 0) AS upper_90
    FROM ML.EXPLAIN_FORECAST(MODEL analytics.arima_houseware_weekly,
                             STRUCT(12 AS horizon, 0.9 AS confidence_level));

    -- ===== 4.3 Forecast + sales projection =====
    CREATE OR REPLACE TABLE analytics.forecast_houseware AS
    WITH f AS (
      SELECT * FROM ML.FORECAST(MODEL analytics.arima_houseware_weekly,
                                STRUCT(12 AS horizon, 0.9 AS confidence_level))
    ),
    p AS (
      SELECT category, SAFE_DIVIDE(SUM(net_sales), SUM(net_units)) AS avg_price
      FROM analytics.fact_houseware_daily
      WHERE sales_date BETWEEN '2011-10-03' AND '2011-12-04'
      GROUP BY category
    )
    SELECT DATE(f.forecast_timestamp) AS week, f.category,
           ROUND(GREATEST(f.forecast_value, 0), 0)                  AS units_fc,
           ROUND(GREATEST(f.prediction_interval_lower_bound, 0), 0) AS units_lo,
           ROUND(GREATEST(f.prediction_interval_upper_bound, 0), 0) AS units_hi,
           ROUND(p.avg_price, 3) AS avg_price,
           ROUND(GREATEST(f.forecast_value, 0) * p.avg_price, 2)                  AS sales_fc,
           ROUND(GREATEST(f.prediction_interval_lower_bound, 0) * p.avg_price, 2) AS sales_lo,
           ROUND(GREATEST(f.prediction_interval_upper_bound, 0) * p.avg_price, 2) AS sales_hi,
           CURRENT_TIMESTAMP() AS model_run_ts
    FROM f JOIN p USING (category);

    -- ===== 4.4 Inventory signals + ABC =====
    CREATE OR REPLACE TABLE analytics.inventory_signals AS
    WITH weeks AS (SELECT DISTINCT week FROM analytics.v_houseware_weekly),
    products AS (
      SELECT stock_code, ANY_VALUE(description) AS description, ANY_VALUE(category) AS category,
             SUM(net_sales) AS annual_net_sales, SUM(net_units) AS annual_net_units
      FROM analytics.fact_houseware_daily WHERE sales_date < '2011-12-05'
      GROUP BY stock_code
    ),
    actual AS (
      SELECT stock_code, DATE_TRUNC(sales_date, WEEK(MONDAY)) AS week, SUM(net_units) AS units
      FROM analytics.fact_houseware_daily WHERE sales_date < '2011-12-05'
      GROUP BY 1, 2
    ),
    grid AS (
      SELECT p.stock_code, w.week, COALESCE(a.units, 0) AS units
      FROM products p CROSS JOIN weeks w
      LEFT JOIN actual a USING (stock_code, week)
    ),
    stats AS (
      SELECT stock_code,
             AVG(IF(week >= '2011-10-03', units, NULL)) AS avg_recent,
             AVG(IF(week <  '2011-10-03', units, NULL)) AS avg_before,
             STDDEV(units) AS sd_units, COUNTIF(units > 0) AS weeks_with_sales
      FROM grid GROUP BY stock_code
    ),
    abc AS (
      SELECT stock_code,
             SUM(annual_net_sales) OVER (ORDER BY annual_net_sales DESC, stock_code)
               / SUM(annual_net_sales) OVER () AS cum_share
      FROM products
    )
    SELECT p.stock_code, p.description, p.category,
           ROUND(p.annual_net_sales, 2) AS annual_net_sales, p.annual_net_units,
           ROUND(s.avg_before, 1) AS avg_weekly_before, ROUND(s.avg_recent, 1) AS avg_weekly_recent,
           ROUND(s.sd_units, 1) AS sd_weekly, s.weeks_with_sales,
           ROUND(1.65 * s.sd_units * SQRT(2), 0) AS safety_stock,
           ROUND(GREATEST(s.avg_recent, 0) * 2 + 1.65 * s.sd_units * SQRT(2), 0) AS reorder_point,
           CASE WHEN a.cum_share <= 0.80 THEN 'A' WHEN a.cum_share <= 0.95 THEN 'B' ELSE 'C' END AS abc_class,
           CASE
             WHEN s.weeks_with_sales < 4            THEN 'Low activity'
             WHEN COALESCE(s.avg_before, 0) <= 0    THEN 'New / no earlier sales'
             WHEN s.avg_recent > 1.5 * s.avg_before THEN 'Fast mover - stockout risk'
             WHEN s.avg_recent < 0.5 * s.avg_before THEN 'Slowing - overstock risk'
             ELSE 'Stable'
           END AS signal
    FROM products p JOIN stats s USING (stock_code) JOIN abc a USING (stock_code);

    -- ===== Alerts: weeks outside the forecast range =====
    CREATE TABLE IF NOT EXISTS ops.alerts (
      alert_ts TIMESTAMP, category STRING, week DATE, units INT64,
      units_lo FLOAT64, units_hi FLOAT64);

    INSERT INTO ops.alerts (alert_ts, category, week, units, units_lo, units_hi)
    WITH expected AS (
      SELECT category, DATE(forecast_timestamp) AS week,
             prediction_interval_lower_bound AS lo, prediction_interval_upper_bound AS hi
      FROM ML.FORECAST(MODEL analytics.arima_backtest,
                       STRUCT(9 AS horizon, 0.9 AS confidence_level))
      UNION ALL
      SELECT category, week, units_lo, units_hi FROM analytics.forecast_houseware
    )
    SELECT CURRENT_TIMESTAMP(), a.category, a.week, a.units, e.lo, e.hi
    FROM analytics.v_houseware_weekly a
    JOIN expected e USING (category, week)
    WHERE (a.units < e.lo OR a.units > e.hi)
      AND NOT EXISTS (SELECT 1 FROM ops.alerts x
                      WHERE x.category = a.category AND x.week = a.week);

    -- ===== Log success =====
    INSERT INTO ops.refresh_log
    VALUES (started, CURRENT_TIMESTAMP(), 'SUCCESS', NULL);

  EXCEPTION WHEN ERROR THEN
    INSERT INTO ops.refresh_log
    VALUES (started, CURRENT_TIMESTAMP(), 'FAILED', @@error.message);
    RAISE USING MESSAGE = @@error.message;
  END;
END;
