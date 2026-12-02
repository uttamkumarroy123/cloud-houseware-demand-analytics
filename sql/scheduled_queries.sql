-- BigQuery scheduled queries (BigQuery > Scheduled queries), location us-central1.
-- Create each one separately. The second query fails on purpose when new alerts
-- appear, so a Cloud Monitoring alert on failed scheduled-query runs notifies the team.


-- ===== 1) weekly-unusual-shift-alerts · every Monday 07:00 =====
-- Adds weeks whose demand fell outside the 90% forecast range to ops.alerts.

CREATE TABLE IF NOT EXISTS ops.alerts (
  alert_ts  TIMESTAMP,
  category  STRING,
  week      DATE,
  units     INT64,
  units_lo  FLOAT64,
  units_hi  FLOAT64
);

INSERT INTO ops.alerts (alert_ts, category, week, units, units_lo, units_hi)
WITH expected AS (
  -- backtest forecast for the hidden Oct–Nov 2011 weeks
  SELECT category, DATE(forecast_timestamp) AS week,
         prediction_interval_lower_bound AS lo,
         prediction_interval_upper_bound AS hi
  FROM ML.FORECAST(MODEL analytics.arima_backtest,
                   STRUCT(9 AS horizon, 0.9 AS confidence_level))
  UNION ALL
  -- live forecast, used once newer weeks are loaded
  SELECT category, week, units_lo, units_hi
  FROM analytics.forecast_houseware
)
SELECT CURRENT_TIMESTAMP(), a.category, a.week, a.units, e.lo, e.hi
FROM analytics.v_houseware_weekly a
JOIN expected e USING (category, week)
WHERE (a.units < e.lo OR a.units > e.hi)
  AND NOT EXISTS (                       -- don't add the same week twice
        SELECT 1 FROM ops.alerts x
        WHERE x.category = a.category AND x.week = a.week);


-- ===== 2) daily-unusual-shift-check · every day 07:30 =====
-- Raises an error (and so a monitoring alert) if alerts were added in the last 24 hours.

SELECT
  IF(COUNT(*) = 0,
     'OK - no new unusual shifts',
     ERROR(CONCAT(
       'UNUSUAL_SHIFT_ALERT: ', CAST(COUNT(*) AS STRING),
       ' new week(s) outside the 90% forecast range: ',
       STRING_AGG(
         CONCAT(category, ' w/c ', CAST(week AS STRING), ' = ', CAST(units AS STRING),
                ' units (expected ', CAST(ROUND(units_lo) AS STRING), '-',
                CAST(ROUND(units_hi) AS STRING), ', ',
                IF(units > units_hi, 'ABOVE', 'BELOW'), ')'),
         '; ' ORDER BY week)))
  ) AS unusual_shift_check
FROM ops.alerts
WHERE alert_ts >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 24 HOUR);
