#!/bin/bash
# Full backup of the cloud-powered-houseware project
PROJECT_ID=cloud-powered-houseware
REGION=us-central1
STAMP=$(date +%Y-%m-%d_%H%M)
BKT=gs://${PROJECT_ID}-backup
DEST=$BKT/$STAMP
LOCAL=~/backup_$STAMP
mkdir -p $LOCAL/{code,config,bigquery_ddl,bigquery_data,raw_files}

# small helpers
cat > /tmp/list_tables.py <<'PY'
import sys, json
txt = sys.stdin.read().strip()
for t in (json.loads(txt) if txt else []):
    if t.get("type") == "TABLE":
        print(t["tableReference"]["tableId"])
PY
cat > /tmp/ddl_to_sql.py <<'PY'
import sys, json
txt = sys.stdin.read().strip()
for r in (json.loads(txt) if txt else []):
    print(f"-- {r['name']}\n{r['ddl']}\n")
PY

echo "== 1. Backup bucket"
gcloud storage buckets describe $BKT >/dev/null 2>&1 || \
  gcloud storage buckets create $BKT --location=$REGION \
    --uniform-bucket-level-access --public-access-prevention

echo "== 2. Code"
for D in ingest forecast alerts; do [ -d ~/$D ] && cp -r ~/$D $LOCAL/code/; done
cp ~/backup.sh $LOCAL/code/ 2>/dev/null

echo "== 3. Raw files"
gcloud storage cp -r "gs://${PROJECT_ID}-raw/*" $LOCAL/raw_files/

echo "== 4. BigQuery: data (Parquet) and definitions (SQL)"
for DS in raw curated analytics ops; do
  for T in $(bq ls --max_results=1000 --format=json $PROJECT_ID:$DS | python3 /tmp/list_tables.py); do
    echo "   exporting $DS.$T"
    bq -q extract --location=$REGION --destination_format=PARQUET \
      "$PROJECT_ID:$DS.$T" "$DEST/bigquery_data/$DS/$T/part-*.parquet"
  done
  bq -q query --location=$REGION --use_legacy_sql=false --format=json --max_rows=10000 \
    "SELECT table_name AS name, ddl FROM \`$PROJECT_ID.$DS\`.INFORMATION_SCHEMA.TABLES
     UNION ALL
     SELECT routine_name, ddl FROM \`$PROJECT_ID.$DS\`.INFORMATION_SCHEMA.ROUTINES" \
    | python3 /tmp/ddl_to_sql.py > $LOCAL/bigquery_ddl/$DS.sql
  bq ls --models --format=json $PROJECT_ID:$DS > $LOCAL/bigquery_ddl/${DS}_models.json 2>/dev/null
done
gcloud storage cp -r "$DEST/bigquery_data/*" $LOCAL/bigquery_data/

echo "== 5. Service configuration"
C=$LOCAL/config
gcloud functions describe ingest-online-retail --region=$REGION > $C/function_ingest.yaml
gcloud run jobs describe houseware-forecast --region=$REGION --format=export > $C/run_job_forecast.yaml
gcloud scheduler jobs list --location=$REGION --format=yaml > $C/scheduler_jobs.yaml
gcloud eventarc triggers list --location=$REGION --format=yaml > $C/eventarc_triggers.yaml
bq ls --transfer_config --transfer_location=$REGION --project_id=$PROJECT_ID --format=prettyjson > $C/scheduled_queries.json
gcloud alpha monitoring policies list --format=json > $C/alert_policies.json 2>/dev/null
gcloud beta monitoring channels list --format=json > $C/notification_channels.json 2>/dev/null
gcloud logging metrics list --format=json > $C/log_metrics.json
gcloud projects get-iam-policy $PROJECT_ID --format=json > $C/iam_policy.json
gcloud iam service-accounts list --format=json > $C/service_accounts.json
for B in raw processed; do
  gcloud storage buckets describe gs://${PROJECT_ID}-$B --format=json > $C/bucket_$B.json
done

echo "== 6. Zip and store"
cd ~ && zip -qr backup_$STAMP.zip backup_$STAMP
gcloud storage cp ~/backup_$STAMP.zip $DEST/
echo ""
echo "DONE"
echo "  Bucket copy : $DEST/"
echo "  Local ZIP   : ~/backup_$STAMP.zip  ($(du -h ~/backup_$STAMP.zip | cut -f1))"
