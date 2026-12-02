import io, os, datetime
import functions_framework
import pandas as pd
from google.cloud import storage, bigquery

PROJECT   = os.environ.get("PROJECT_ID", "cloud-powered-houseware")
PROCESSED = f"{PROJECT}-processed"
TABLE     = f"{PROJECT}.raw.online_retail"
AUDIT     = f"{PROJECT}.ops.load_audit"

# Online Retail II uses different column names; map them to one schema
RENAME   = {"Invoice": "InvoiceNo", "Price": "UnitPrice", "Customer ID": "CustomerID"}
EXPECTED = ["InvoiceNo", "StockCode", "Description", "Quantity",
            "InvoiceDate", "UnitPrice", "CustomerID", "Country"]

@functions_framework.cloud_event
def ingest(event):
    bucket, name = event.data["bucket"], event.data["name"]
    if not name.lower().endswith(".xlsx"):
        print(f"Skipping non-XLSX file: {name}")
        return

    gcs, bq = storage.Client(), bigquery.Client()
    data = gcs.bucket(bucket).blob(name).download_as_bytes()

    # read every sheet (Online Retail II has two) and stack them
    sheets = pd.read_excel(io.BytesIO(data), sheet_name=None)
    df = pd.concat(sheets.values(), ignore_index=True).rename(columns=RENAME)

    missing = set(EXPECTED) - set(df.columns)
    if missing:
        raise ValueError(f"Schema check failed, missing columns: {missing}")

    df = df[EXPECTED]
    df["InvoiceNo"]  = df["InvoiceNo"].astype(str)
    df["StockCode"]  = df["StockCode"].astype(str)
    df["CustomerID"] = df["CustomerID"].astype("Int64").astype("string")
    df["source_file"] = name
    df["ingested_at"] = datetime.datetime.now(datetime.timezone.utc)

    out = name.rsplit(".", 1)[0] + ".csv"
    gcs.bucket(PROCESSED).blob(out).upload_from_string(
        df.to_csv(index=False), content_type="text/csv")

    schema = [
        bigquery.SchemaField("InvoiceNo", "STRING"),
        bigquery.SchemaField("StockCode", "STRING"),
        bigquery.SchemaField("Description", "STRING"),
        bigquery.SchemaField("Quantity", "INT64"),
        bigquery.SchemaField("InvoiceDate", "DATETIME"),
        bigquery.SchemaField("UnitPrice", "NUMERIC"),
        bigquery.SchemaField("CustomerID", "STRING"),
        bigquery.SchemaField("Country", "STRING"),
        bigquery.SchemaField("source_file", "STRING"),
        bigquery.SchemaField("ingested_at", "TIMESTAMP"),
    ]
    job = bq.load_table_from_uri(
        f"gs://{PROCESSED}/{out}", TABLE,
        job_config=bigquery.LoadJobConfig(
            source_format=bigquery.SourceFormat.CSV,
            skip_leading_rows=1,
            allow_quoted_newlines=True,
            write_disposition="WRITE_TRUNCATE",
            schema=schema))
    job.result()

    errors = bq.insert_rows_json(AUDIT, [{
        "source_file": name,
        "rows_loaded": len(df),
        "loaded_at": datetime.datetime.now(datetime.timezone.utc).isoformat()}])
    if errors:
        print(f"Audit insert errors: {errors}")

    print(f"Loaded {len(df)} rows from {name} into {TABLE}")

    # start the full refresh in BigQuery (runs on its own; we don't wait)
    refresh = bq.query(f"CALL `{PROJECT}.analytics.sp_refresh_all`()",
                       location="us-central1")
    print(f"Started refresh job {refresh.job_id}")
