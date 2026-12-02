# Cloud-Powered Houseware Demand Analytics & Sales Projection

An end-to-end data pipeline on Google Cloud that turns a year of online retail transactions into houseware demand forecasts, a 12-week sales projection and inventory signals, delivered through a Looker Studio dashboard. University course project by Group 8.

## Highlights

- **Data:** 541,909 invoice lines cleaned to 531,172 lines, of which 169,480 are houseware (1,143 products in 5 categories).
- **Sales:** £3.58M net houseware sales, a 7.78% return rate and 4,133 customers.
- **Inventory:** 284 A-class products (a quarter of the range) generate 80% of houseware sales; 114 of them are fast movers at stockout risk.
- **Forecast:** £1.48M projected houseware sales for 5 Dec 2011 – 26 Feb 2012, 2.3× the same weeks a year earlier. With one year of history the model carries the autumn peak into winter, so the lower bound is the safer plan.
- **Operations:** fully automated (on every upload and every Monday), monitored with Cloud Monitoring alerts, and covered by free credits.

## Architecture

```mermaid
flowchart LR
    A[Online_Retail.xlsx] --> B[Cloud Storage<br/>raw bucket]
    B -- Eventarc trigger --> C[Cloud Run function<br/>ingest]
    C --> D[(BigQuery<br/>raw · curated · analytics · ops)]
    D <--> E[Forecasting<br/>BigQuery ML ARIMA_PLUS<br/>+ Python job on Cloud Run]
    D --> F[Looker Studio<br/>5-page dashboard]
    G[Cloud Scheduler<br/>Mondays 06:00] --> E
```

1. Uploading the file to the raw bucket triggers the **ingest** function, which converts it to CSV, checks the columns, loads `raw.online_retail` and writes an audit row.
2. The function starts the stored procedure **`analytics.sp_refresh_all`**, which cleans the data, classifies houseware products, runs data-quality checks, retrains the BigQuery ML forecast, builds the sales projection and inventory signals, and records unusual demand shifts.
3. Every Monday, Cloud Scheduler runs the **forecast** job: a full refresh, a Python Holt forecast for comparison, and the model comparison table.
4. Looker Studio reads only the `analytics` and `ops` datasets.

## Repository structure

| Path | What it is |
| --- | --- |
| `ingest/` | Cloud Run function (Python) that loads each uploaded workbook into BigQuery |
| `forecast/` | Cloud Run job (Python + Dockerfile): refresh, Holt forecast, model comparison |
| `sql/raw.sql`, `sql/curated.sql`, `sql/analytics.sql`, `sql/ops.sql` | BigQuery tables, views and the `sp_refresh_all` stored procedure, exported from the project |
| `sql/backtest.sql` | One-off backtest model and naive-vs-ARIMA_PLUS comparison |
| `sql/scheduled_queries.sql` | Weekly unusual-shift alerts and the daily check that triggers a monitoring alert |
| `scripts/backup.sh` | Backs up code, data, SQL and configuration to Cloud Storage and a ZIP |

## Google Cloud services

Cloud Storage · Cloud Run functions · Eventarc · BigQuery · BigQuery ML (ARIMA_PLUS) · Cloud Run jobs · Cloud Build · Cloud Scheduler · BigQuery scheduled queries · Cloud Logging · Cloud Monitoring · IAM · Looker Studio

## Deploying it yourself

These steps assume a Google Cloud project with billing enabled and the commands run from the repository root in Cloud Shell.

**1. Set variables and enable the APIs**

```bash
export PROJECT_ID=your-project-id
export REGION=us-central1
gcloud config set project $PROJECT_ID
gcloud services enable storage.googleapis.com bigquery.googleapis.com bigquerydatatransfer.googleapis.com \
  run.googleapis.com cloudfunctions.googleapis.com cloudbuild.googleapis.com eventarc.googleapis.com \
  artifactregistry.googleapis.com pubsub.googleapis.com cloudscheduler.googleapis.com logging.googleapis.com monitoring.googleapis.com
```

**2. Create the buckets and datasets**

```bash
gcloud storage buckets create gs://$PROJECT_ID-raw --location=$REGION --uniform-bucket-level-access --public-access-prevention
gcloud storage buckets create gs://$PROJECT_ID-processed --location=$REGION --uniform-bucket-level-access --public-access-prevention
for DS in raw curated analytics ops; do bq --location=$REGION mk -d $DS; done
```

**3. Create the BigQuery objects.** The SQL files name the original project, so point them at yours first. Then run `ops.sql`, `raw.sql`, `curated.sql` and `analytics.sql`, in that order, in the BigQuery editor (location `us-central1`); each file runs top to bottom.

```bash
sed -i "s/cloud-powered-houseware/$PROJECT_ID/g" sql/*.sql
```

**4. Create the service accounts.** `sa-ingest` needs read access to the raw bucket, write access to the processed bucket, and BigQuery Data Editor, BigQuery Job User, Eventarc Event Receiver and Cloud Run Invoker on the project. `sa-forecast` needs BigQuery Data Editor, BigQuery Job User and Cloud Run Invoker. Cloud Storage triggers also need the Cloud Storage service agent to be able to publish events:

```bash
PROJECT_NUMBER=$(gcloud projects describe $PROJECT_ID --format='value(projectNumber)')
gcloud projects add-iam-policy-binding $PROJECT_ID \
  --member="serviceAccount:service-$PROJECT_NUMBER@gs-project-accounts.iam.gserviceaccount.com" \
  --role=roles/pubsub.publisher
```

**5. Deploy the ingest function**

```bash
gcloud functions deploy ingest-online-retail --gen2 --runtime=python312 --source=ingest \
  --region=$REGION --entry-point=ingest --memory=2GiB --timeout=540s \
  --set-env-vars=PROJECT_ID=$PROJECT_ID \
  --service-account=sa-ingest@$PROJECT_ID.iam.gserviceaccount.com \
  --trigger-service-account=sa-ingest@$PROJECT_ID.iam.gserviceaccount.com \
  --trigger-event-filters="type=google.cloud.storage.object.v1.finalized" \
  --trigger-event-filters="bucket=$PROJECT_ID-raw"
```

**6. Load the data.** Download `Online Retail.xlsx` from the [UCI dataset page](https://archive.ics.uci.edu/dataset/352/online+retail) (unzip it if it arrives as a ZIP), rename it `Online_Retail.xlsx` and upload it:

```bash
gcloud storage cp Online_Retail.xlsx gs://$PROJECT_ID-raw/online_retail/ingest_date=$(date +%F)/
```

**7. Build the backtest once,** then refresh. The first automatic refresh stops at its alert step until the backtest model exists.

```sql
-- in the BigQuery editor, location us-central1: run sql/backtest.sql, then
CALL analytics.sp_refresh_all();
```

**8. Deploy and schedule the forecast job**

```bash
gcloud run jobs deploy houseware-forecast --source=forecast --region=$REGION \
  --memory=2Gi --task-timeout=1800 \
  --service-account=sa-forecast@$PROJECT_ID.iam.gserviceaccount.com \
  --set-env-vars=PROJECT_ID=$PROJECT_ID
gcloud scheduler jobs create http weekly-forecast --location=$REGION \
  --schedule="0 6 * * 1" --time-zone="America/New_York" \
  --uri="https://$REGION-run.googleapis.com/apis/run.googleapis.com/v1/namespaces/$PROJECT_ID/jobs/houseware-forecast:run" \
  --http-method=POST \
  --oauth-service-account-email=sa-forecast@$PROJECT_ID.iam.gserviceaccount.com
```

**9. Add alerts and the dashboard.** Create the two scheduled queries in `sql/scheduled_queries.sql`, add a Cloud Monitoring alert for failed scheduled-query runs, and build the Looker Studio report on the `analytics` and `ops` datasets.

## Data

The project uses the **Online Retail** dataset: all transactions of a UK-based online retailer between 1 December 2010 and 9 December 2011. The data is not stored in this repository; download it from the UCI Machine Learning Repository.

> Chen, D. (2015). Online Retail [Dataset]. UCI Machine Learning Repository. https://doi.org/10.24432/C5BW33. Licensed under CC BY 4.0.

## Team

Group 8: Uttam Kumar Roy, Al Shahriar, Kulwinder, Sanju, Peter Ayodele and Elijah Gbenga.
