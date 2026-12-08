CREATE TABLE quarantine.crm_cust_info (
    cst_id BIGINT,
    cst_key NVARCHAR(50),
    cst_firstname NVARCHAR(50),
    cst_lastname NVARCHAR(50),
    cst_marital_status NVARCHAR(50),
    cst_gndr NVARCHAR(50),
    cst_create_date DATETIME2,
    load_date DATETIME2,
    source_file NVARCHAR(200),
    dq_reason NVARCHAR(100)
)
GO

CREATE TABLE quarantine.crm_prd_info (
    prd_id BIGINT,
    prd_key NVARCHAR(50),
    cat_id NVARCHAR(50),
    prd_nm NVARCHAR(50),
    prd_cost FLOAT,
    prd_line NVARCHAR(50),
    prd_start_dt DATETIME,
    load_date DATETIME,
    source_file NVARCHAR(200),
    dq_reason NVARCHAR(100)
)
GO

CREATE TABLE quarantine.crm_sales_details (
    sls_ord_num NVARCHAR(50),
    sls_prd_key NVARCHAR(50),
    sls_cust_id NVARCHAR(50),
    sls_order_dt DATETIME,
    sls_ship_dt DATETIME,
    sls_due_dt DATETIME,
    sls_sales FLOAT,
    sls_quantity INT,
    sls_price FLOAT,
    load_date DATETIME,
    source_file NVARCHAR(200),
    dq_reason NVARCHAR(100)
)
GO

CREATE TABLE quarantine.erp_cust_az12(
    cid NVARCHAR(50),
    bdate DATETIME,
    gen NVARCHAR(50),
    load_date DATETIME,
    source_file NVARCHAR(200),
    dq_reason NVARCHAR(100)
)
GO


CREATE TABLE quarantine.erp_loc_a101 (
    cid NVARCHAR(50),
    cntry NVARCHAR(50),
    load_date DATETIME,
    source_file NVARCHAR(200),
    dq_reason NVARCHAR(100)
)
GO

CREATE TABLE quarantine.erp_px_cat_g1v2 (
    id NVARCHAR(50),
    cat NVARCHAR(100),
    subcat NVARCHAR(100),
    maintenance NVARCHAR(10),
    load_date DATETIME,
    source_file NVARCHAR(200),
    dq_reason NVARCHAR(100)
)
GO
