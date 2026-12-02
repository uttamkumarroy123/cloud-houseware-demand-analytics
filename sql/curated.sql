-- category_override
CREATE TABLE `cloud-powered-houseware.curated.category_override`
(
  stock_code STRING,
  category STRING
);

-- dim_product_category
CREATE TABLE `cloud-powered-houseware.curated.dim_product_category`
(
  stock_code STRING,
  description STRING,
  category STRING
);

-- sales_lines
CREATE TABLE `cloud-powered-houseware.curated.sales_lines`
(
  invoice_no STRING,
  stock_code STRING,
  description STRING,
  quantity INT64,
  invoice_ts DATETIME,
  unit_price NUMERIC,
  customer_id STRING,
  country STRING,
  market STRING,
  is_cancellation BOOL,
  is_return BOOL,
  line_sales NUMERIC
)
PARTITION BY DATE(invoice_ts)
CLUSTER BY stock_code, country;

-- dim_product
CREATE TABLE `cloud-powered-houseware.curated.dim_product`
(
  stock_code STRING,
  description STRING
);

