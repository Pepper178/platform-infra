-- Olist Brazilian E-Commerce sample (Kaggle olistbr/brazilian-ecommerce, CC BY-NC-SA 4.0) in DB sample_olist.
-- Idempotent: safe to re-run (make seed-samples truncates and reloads the data).
-- Column names are kept exactly as in the CSVs (including the source typos *_lenght); renaming happens in dbt stg.
-- Zip code prefixes are text (leading zeros). raw_reader gets read-only access (StarRocks JDBC catalog raw_olist).

CREATE SCHEMA IF NOT EXISTS olist;

CREATE TABLE IF NOT EXISTS olist.customers (
  customer_id              text PRIMARY KEY,
  customer_unique_id       text NOT NULL,
  customer_zip_code_prefix text,
  customer_city            text,
  customer_state           char(2)
);

-- no primary key: the source has duplicate zip/coordinate rows
CREATE TABLE IF NOT EXISTS olist.geolocation (
  geolocation_zip_code_prefix text,
  geolocation_lat             double precision,
  geolocation_lng             double precision,
  geolocation_city            text,
  geolocation_state           char(2)
);

CREATE TABLE IF NOT EXISTS olist.orders (
  order_id                      text PRIMARY KEY,
  customer_id                   text NOT NULL,
  order_status                  text,
  order_purchase_timestamp      timestamp,
  order_approved_at             timestamp,
  order_delivered_carrier_date  timestamp,
  order_delivered_customer_date timestamp,
  order_estimated_delivery_date timestamp
);

CREATE TABLE IF NOT EXISTS olist.order_items (
  order_id            text,
  order_item_id       integer,
  product_id          text,
  seller_id           text,
  shipping_limit_date timestamp,
  price               numeric(12,2),
  freight_value       numeric(12,2),
  PRIMARY KEY (order_id, order_item_id)
);

CREATE TABLE IF NOT EXISTS olist.order_payments (
  order_id             text,
  payment_sequential   integer,
  payment_type         text,
  payment_installments integer,
  payment_value        numeric(12,2),
  PRIMARY KEY (order_id, payment_sequential)
);

-- no primary key: review_id repeats in the source
CREATE TABLE IF NOT EXISTS olist.order_reviews (
  review_id               text,
  order_id                text,
  review_score            smallint,
  review_comment_title    text,
  review_comment_message  text,
  review_creation_date    timestamp,
  review_answer_timestamp timestamp
);

CREATE TABLE IF NOT EXISTS olist.products (
  product_id                 text PRIMARY KEY,
  product_category_name      text,
  product_name_lenght        integer,
  product_description_lenght integer,
  product_photos_qty         integer,
  product_weight_g           integer,
  product_length_cm          integer,
  product_height_cm          integer,
  product_width_cm           integer
);

CREATE TABLE IF NOT EXISTS olist.sellers (
  seller_id              text PRIMARY KEY,
  seller_zip_code_prefix text,
  seller_city            text,
  seller_state           char(2)
);

CREATE TABLE IF NOT EXISTS olist.product_category_name_translation (
  product_category_name         text PRIMARY KEY,
  product_category_name_english text
);

-- raw_reader: read-only (task 04 pg_hba lets it connect to sample_olist only)
GRANT CONNECT ON DATABASE sample_olist TO raw_reader;
GRANT USAGE ON SCHEMA olist TO raw_reader;
GRANT SELECT ON ALL TABLES IN SCHEMA olist TO raw_reader;
ALTER DEFAULT PRIVILEGES IN SCHEMA olist GRANT SELECT ON TABLES TO raw_reader;
REVOKE CREATE ON SCHEMA olist FROM PUBLIC;
