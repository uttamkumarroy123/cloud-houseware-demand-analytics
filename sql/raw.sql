-- online_retail
CREATE TABLE `cloud-powered-houseware.raw.online_retail`
(
  InvoiceNo STRING,
  StockCode STRING,
  Description STRING,
  Quantity INT64,
  InvoiceDate DATETIME,
  UnitPrice NUMERIC,
  CustomerID STRING,
  Country STRING,
  source_file STRING,
  ingested_at TIMESTAMP
);

