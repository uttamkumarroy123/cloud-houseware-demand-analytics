-- Run once in BigQuery (location: us-central1), after the first data load.
-- Builds the backtest model and the naive-vs-ARIMA_PLUS comparison that
-- analytics.sp_refresh_all and forecast/forecast.py rely on.

-- 1) Backtest model: trained on weeks before 3 Oct 2011, tested on the 9 weeks after
CREATE OR REPLACE MODEL analytics.arima_backtest
OPTIONS (
  model_type                = 'ARIMA_PLUS',
  time_series_timestamp_col = 'week',
  time_series_data_col      = 'units',
  time_series_id_col        = 'category',
  data_frequency            = 'WEEKLY',
  holiday_region            = 'GB',
  clean_spikes_and_dips     = TRUE,
  decompose_time_series     = TRUE
) AS
SELECT week, category, units
FROM analytics.v_houseware_weekly
WHERE week < '2011-10-03';

-- 2) Naive baseline (average of the last 4 training weeks) vs ARIMA_PLUS, per category
CREATE OR REPLACE TABLE analytics.backtest_results AS
WITH actual AS (
  SELECT week, category, units
  FROM analytics.v_houseware_weekly
  WHERE week >= '2011-10-03'
),
arima AS (
  SELECT category, DATE(forecast_timestamp) AS week, forecast_value
  FROM ML.FORECAST(MODEL analytics.arima_backtest, STRUCT(9 AS horizon))
),
naive AS (
  SELECT category, AVG(units) AS baseline
  FROM (
    SELECT category, units,
           ROW_NUMBER() OVER (PARTITION BY category ORDER BY week DESC) AS rn
    FROM analytics.v_houseware_weekly
    WHERE week < '2011-10-03'
  )
  WHERE rn <= 4
  GROUP BY category
)
SELECT
  a.category,
  ROUND(AVG(ABS(a.units - n.baseline)), 0)                       AS naive_mae,
  ROUND(AVG(ABS(a.units - r.forecast_value)), 0)                 AS arima_mae,
  ROUND(AVG(ABS(a.units - n.baseline) / a.units) * 100, 1)       AS naive_mape_pct,
  ROUND(AVG(ABS(a.units - r.forecast_value) / a.units) * 100, 1) AS arima_mape_pct,
  IF(AVG(ABS(a.units - r.forecast_value)) < AVG(ABS(a.units - n.baseline)),
     'ARIMA_PLUS', 'Naive') AS winner
FROM actual a
JOIN naive n USING (category)
LEFT JOIN arima r USING (category, week)
GROUP BY a.category;
