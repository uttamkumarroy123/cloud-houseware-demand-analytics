import os
import pandas as pd
from google.cloud import bigquery
from statsmodels.tsa.holtwinters import ExponentialSmoothing

PROJECT  = os.environ.get("PROJECT_ID", "cloud-powered-houseware")
LOCATION = "us-central1"
CUTOFF   = pd.Timestamp("2011-10-03")
HORIZON  = 12

bq = bigquery.Client(project=PROJECT, location=LOCATION)

# 1) Full refresh: tables, BigQuery ML model, inventory, alerts (waits ~3-5 min)
print("Starting sp_refresh_all ...")
bq.query(f"CALL `{PROJECT}.analytics.sp_refresh_all`()").result()
print("sp_refresh_all finished")

# 2) Python Holt forecast on the refreshed data
df = bq.query(
    f"SELECT week, category, units FROM `{PROJECT}.analytics.v_houseware_weekly`"
).to_dataframe()
df["week"] = pd.to_datetime(df["week"])

def fit_forecast(y, steps):
    model = ExponentialSmoothing(
        y, trend="add", damped_trend=True, initialization_method="estimated"
    ).fit()
    return model.forecast(steps).clip(lower=0)

backtest_rows, forecast_rows = [], []
for cat, g in df.groupby("category"):
    y = (g.set_index("week")["units"].astype(float)
           .sort_index().asfreq("W-MON").interpolate())
    train, test = y[y.index < CUTOFF], y[y.index >= CUTOFF]
    bt = fit_forecast(train, len(test))
    bt.index = test.index
    for wk in test.index:
        backtest_rows.append({"week": wk.date(), "category": cat,
                              "actual": float(test[wk]), "forecast": float(bt[wk]),
                              "model": "holt_damped"})
    print(f"{cat}: backtest MAPE {(abs(test - bt) / test).mean() * 100:.1f}%")
    fc = fit_forecast(y, HORIZON)
    for wk, v in fc.items():
        forecast_rows.append({"week": wk.date(), "category": cat,
                              "units_fc": round(float(v), 0), "model": "holt_damped"})

def save(rows, table, schema):
    bq.load_table_from_dataframe(
        pd.DataFrame(rows), f"{PROJECT}.analytics.{table}",
        job_config=bigquery.LoadJobConfig(write_disposition="WRITE_TRUNCATE",
                                          schema=schema)).result()
    print(f"Wrote {len(rows)} rows to analytics.{table}")

F = bigquery.SchemaField
save(backtest_rows, "backtest_python",
     [F("week", "DATE"), F("category", "STRING"), F("actual", "FLOAT64"),
      F("forecast", "FLOAT64"), F("model", "STRING")])
save(forecast_rows, "forecast_python",
     [F("week", "DATE"), F("category", "STRING"),
      F("units_fc", "FLOAT64"), F("model", "STRING")])

# 3) Rebuild the model comparison table
bq.query(f"""
CREATE OR REPLACE TABLE `{PROJECT}.analytics.model_comparison` AS
WITH py AS (
  SELECT category,
         ROUND(AVG(ABS(actual - forecast)), 0)                AS python_mae,
         ROUND(AVG(ABS(actual - forecast) / actual) * 100, 1) AS python_mape_pct
  FROM `{PROJECT}.analytics.backtest_python`
  GROUP BY category
)
SELECT b.category, b.naive_mape_pct, b.arima_mape_pct, py.python_mape_pct,
  (SELECT m FROM UNNEST([
      STRUCT('Naive' AS m, b.naive_mape_pct AS v),
      STRUCT('ARIMA_PLUS', b.arima_mape_pct),
      STRUCT('Holt (Python)', py.python_mape_pct)])
   ORDER BY v LIMIT 1) AS best_model
FROM `{PROJECT}.analytics.backtest_results` b
JOIN py USING (category)
""").result()
print("model_comparison rebuilt. Weekly run complete.")
