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
    source_file DATETIME
)
GO
