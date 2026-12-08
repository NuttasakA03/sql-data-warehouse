/*
============================================================
TRANSFORMATION AND LOAD DATA IN BRONZE LAYER TO SILVER LAYER
============================================================
Scripts purpose: 
	this script going to create store procedures to transform data from bronze layer to silver layer.
	If data exists, It will deleted and reloaded. The script loaded data from bronze layer in each six tables we had created
Usage Example:
	EXEC silver.load_silver
WARNING: 
	This script will deleted all data in tables.
	Make sure you have backups before running this script
*/

-- Create or Alter store procedures
CREATE OR ALTER PROCEDURE silver.load_silver AS
BEGIN
	DECLARE @start_time DATETIME, @end_time DATETIME, @whole_start_time DATETIME, @whole_end_time DATETIME, @last_load DATETIME
    DECLARE @silver_inserted BIGINT, @bronze_row BIGINT, @quarantine_row BIGINT, @dupplicate_dropped BIGINT, @unchange_skipped BIGINT, @changed_row BIGINT

	BEGIN TRY
        BEGIN TRANSACTION
            PRINT '===================='
            PRINT 'Loading Silver Layer'
            PRINT '===================='
        
            PRINT '------------------'
            PRINT 'Loading CRM Tables'
            PRINT '------------------'

            PRINT 'crm_cust_info'
            
            SET @start_time = GETDATE()
            SET @whole_start_time = GETDATE() 
            SET @last_load = COALESCE((SELECT last_load FROM etl.watermark WHERE table_name = 'crm_cust_info'), '1900-01-01')
            SET @bronze_row = (SELECT COUNT(*) FROM bronze.crm_cust_info WHERE load_date > @last_load)

            DROP TABLE IF EXISTS #cust_sub1

            -- Start Cleaning Data and Add a rank for it 
            SELECT 
              cst_id, cst_key, TRIM(cst_firstname) AS cst_firstname, TRIM(cst_lastname) AS cst_lastname, 
              CASE 
                WHEN TRIM(UPPER(cst_marital_status)) = 'S' THEN 'Single'
                WHEN TRIM(UPPER(cst_marital_status)) = 'M' THEN 'Married'
                ELSE 'n/a'
              END AS cst_marital_status,
              CASE 
                WHEN TRIM(UPPER(cst_gndr)) = 'F' THEN 'Female'
                WHEN TRIM(UPPER(cst_gndr)) = 'M' THEN 'Male'
                ELSE 'n/a'
              END AS cst_gndr,
              cst_create_date, load_date,
              ROW_NUMBER() OVER(PARTITION BY cst_key ORDER BY load_date DESC) AS rn
            INTO #cust_sub1 
            FROM bronze.crm_cust_info
            WHERE load_date > @last_load 
            
            PRINT '------------------------------------------------'
            PRINT 'Start change is_current and valid_to to old data'
            PRINT '------------------------------------------------'

            -- count unchange_row
            SET @unchange_skipped = (
                SELECT 
                    COUNT(*)
                FROM #cust_sub1 AS s
                JOIN silver.crm_cust_info AS t
                    ON t.cst_key = s.cst_key 
                    AND t.is_current = 1
                WHERE s.rn = 1 AND s.cst_id IS NOT NULL
                    AND NOT EXISTS (SELECT s.cst_firstname, s.cst_lastname, s.cst_marital_status, s.cst_gndr
                                  EXCEPT
                                  SELECT t.cst_firstname, t.cst_lastname, t.cst_marital_status, t.cst_gndr)
            )

            -- Add a valid_to and change a is_current for old data
            MERGE INTO silver.crm_cust_info AS t
            USING (SELECT * FROM #cust_sub1 WHERE rn = 1 AND cst_id IS NOT NULL AND cst_key IS NOT NULL) AS s
              ON t.cst_key = s.cst_key
            WHEN MATCHED AND t.is_current = 1
              AND EXISTS (
                    SELECT s.cst_firstname, s.cst_lastname, s.cst_marital_status, s.cst_gndr
                    EXCEPT
                    SELECT t.cst_firstname, t.cst_lastname, t.cst_marital_status, t.cst_gndr)
            THEN UPDATE SET
              t.is_current = 0,
              t.valid_to = DATEADD(SECOND, -1, s.load_date);

            SET @changed_row = @@ROWCOUNT
            PRINT CONCAT('Changed: ', @changed_row, ' Rows')

            PRINT '-----------------------------------------------'
            PRINT 'Start insert new data into silver.crm_cust_info'
            PRINT '-----------------------------------------------'

            -- Start insert data into silver layer base on rn = 1
            INSERT INTO silver.crm_cust_info (
              cst_id, cst_key, cst_firstname, cst_lastname, cst_marital_status, cst_gndr, cst_create_date, valid_from, valid_to, is_current
            )
            SELECT s.cst_id, s.cst_key, s.cst_firstname, s.cst_lastname, s.cst_marital_status, s.cst_gndr, s.cst_create_date, s.load_date, NULL, 1
            FROM #cust_sub1 AS s
            LEFT JOIN silver.crm_cust_info AS t
                ON t.cst_key = s.cst_key 
                AND t.is_current = 1
            WHERE t.cst_key IS NULL AND s.rn = 1 AND s.cst_id IS NOT NULL AND s.cst_key IS NOT NULL

            SET @silver_inserted = @@ROWCOUNT
            SET @dupplicate_dropped = (SELECT COUNT(*) FROM #cust_sub1 WHERE rn != 1 AND cst_key IS NOT NULL AND cst_id IS NOT NULL)
            SET @quarantine_row = (SELECT COUNT(*) FROM #cust_sub1 WHERE cst_id IS NULL OR cst_key IS NULL)

            PRINT CONCAT('Inserted: ', @silver_inserted, ' Rows')
            PRINT CONCAT(@bronze_row, ' = ', @silver_inserted + @dupplicate_dropped + @quarantine_row + @unchange_skipped)

            -- Update watermark so next times it don't inserted data that it already have
            UPDATE etl.watermark SET
                last_load = COALESCE((SELECT MAX(load_date) FROM #cust_sub1), last_load)
            WHERE table_name = 'crm_cust_info'

            -- Insert a result check into dq_results which bronze_row should = to += all_rows except bronze 
            INSERT INTO etl.dq_results (table_name, bronze_row, silver_inserted, quarantine_rows, duplicates_dropped, unchanged_skip, status)
            VALUES (
                'crm_cust_info',
                @bronze_row, 
                @silver_inserted, 
                @quarantine_row, 
                @dupplicate_dropped, 
                @unchange_skipped, 
                CASE WHEN @bronze_row = @silver_inserted + @quarantine_row + @dupplicate_dropped + @unchange_skipped THEN 'Pass' ELSE 'Fail' END
            )

            -- Add quarantine_row to quarantine table with reason why it fail
            INSERT INTO quarantine.crm_cust_info (
                cst_id, cst_key, cst_firstname, cst_lastname, cst_marital_status,
                cst_gndr, cst_create_date, load_date, source_file, dq_reason
            )
            SELECT 
                *, 
                CASE 
                    WHEN cst_id IS NULL THEN 'cst_id is null'
                    WHEN cst_key IS NULL THEN 'cst_key is null'
                END AS dq_reason
            FROM bronze.crm_cust_info
            WHERE (cst_id IS NULL OR cst_key IS NULL)
                AND load_date > @last_load

            SET @end_time = GETDATE()

            PRINT CONCAT('Use: ', DATEDIFF(SECOND, @start_time, @end_time) , ' Seconds')

            IF @bronze_row != @silver_inserted + @dupplicate_dropped + @unchange_skipped + @quarantine_row
            BEGIN
                PRINT CONCAT('bronze not equal to all ', 'crm_cust_info ', @bronze_row, ' != ', @silver_inserted + @dupplicate_dropped + @unchange_skipped + @quarantine_row);
                THROW 50001, 'bronze not equal to all', 1;
            END
        COMMIT TRANSACTION

        -- Start doing crm_prd_info
        BEGIN TRANSACTION
            PRINT '------------'
            PRINT 'crm_prd_info'

            -- Set variable
            SET @last_load = COALESCE((SELECT MAX(last_load) FROM etl.watermark WHERE table_name = 'crm_prd_info'), '1900-01-01')
            SET @start_time = GETDATE()
            SET @bronze_row = (SELECT COUNT(*) FROM bronze.crm_prd_info WHERE load_date > @last_load)

            DROP TABLE IF EXISTS #prd_sub1
            
            -- Start cleaning data 
            SELECT
                prd_id,
                REPLACE(SUBSTRING(prd_key, 1, 5), '-', '_') AS cat_id,
                SUBSTRING(prd_key, 7, LEN(prd_key)) AS prd_key,
                prd_nm,
                COALESCE(prd_cost, 0) AS prd_cost,
                CASE TRIM(UPPER(prd_line))
                    WHEN 'M' THEN 'Mountain'
                    WHEN 'R' THEN 'Road'
                    WHEN 'S' THEN 'Other Sales'
                    WHEN 'T' THEN 'Touring'
                    ELSE 'n/a'
                END AS prd_line,
                TRY_CAST(prd_start_dt AS DATE) AS prd_start_dt,
                load_date,
                source_file
            INTO #prd_sub1
            FROM bronze.crm_prd_info
            WHERE load_date > @last_load
            
            DROP TABLE IF EXISTS #prd_sub2

            SELECT
                prd_id, cat_id, prd_key, prd_nm, prd_cost, prd_line, prd_start_dt, load_date, source_file,
                ROW_NUMBER() OVER(PARTITION BY prd_key, prd_start_dt ORDER BY load_date DESC) AS rn
            INTO #prd_sub2
            FROM #prd_sub1

            -- Count unchange_row
            SET @unchange_skipped = (
                SELECT 
                    COUNT(*)
                FROM #prd_sub2 AS s
                JOIN silver.crm_prd_info AS t
                    ON t.prd_key = s.prd_key 
                    AND t.prd_start_dt = s.prd_start_dt
                WHERE s.rn = 1 AND s.prd_id IS NOT NULL
                    AND NOT EXISTS (SELECT s.prd_nm, s.prd_cost, s.prd_line, s.prd_start_dt
                                  EXCEPT
                                  SELECT t.prd_nm, t.prd_cost, t.prd_line, t.prd_start_dt)
            )

            PRINT '----------------------------------------------'
            PRINT 'Start insert new data into silver.crm_prd_info'
            
            -- Start insert data into silver layer table
            INSERT INTO silver.crm_prd_info (
                prd_id, cat_id, prd_key, prd_nm, prd_cost, prd_line, prd_start_dt, is_current
            )
            SELECT
                s.prd_id, s.cat_id, s.prd_key, s.prd_nm, s.prd_cost, s.prd_line, s.prd_start_dt, 1
            FROM #prd_sub2 AS s
            LEFT JOIN silver.crm_prd_info AS t
                ON s.prd_key = t.prd_key 
                AND s.prd_start_dt = t.prd_start_dt 
            WHERE t.prd_key IS NULL 
                AND s.prd_id IS NOT NULL 
                AND s.prd_key IS NOT NULL 
                AND s.rn = 1
                AND s.prd_start_dt IS NOT NULL
                AND s.prd_start_dt <= GETDATE()

            SET @silver_inserted = @@ROWCOUNT
            SET @dupplicate_dropped = (SELECT COUNT(*) FROM #prd_sub2 WHERE rn != 1 AND prd_id IS NOT NULL AND prd_key IS NOT NULL AND prd_start_dt IS NOT NULL AND prd_start_dt < GETDATE())
            SET @quarantine_row = (SELECT COUNT(*) FROM #prd_sub2 WHERE prd_id IS NULL OR prd_key IS NULL OR prd_start_dt IS NULL OR prd_start_dt > GETDATE())

            PRINT '----------------------'
            PRINT CONCAT('Inserted: ', @silver_inserted, ' Rows')

            -- Calculate prd_end_dt
            DROP TABLE IF EXISTS #prd_sub3

            SELECT
                prd_id, prd_key, prd_start_dt,
                LEAD(prd_start_dt) OVER(PARTITION BY prd_key ORDER BY prd_start_dt) AS new_end_dt
            INTO #prd_sub3
            FROM silver.crm_prd_info

            MERGE INTO silver.crm_prd_info AS t
            USING (SELECT * FROM #prd_sub3) AS s
                ON t.prd_key = s.prd_key AND t.prd_id = s.prd_id AND t.prd_start_dt = s.prd_start_dt
            WHEN MATCHED 
                AND ISNULL(t.prd_end_dt, '9999-01-01') != ISNULL(DATEADD(DAY, -1, s.new_end_dt), '9999-01-01')
            THEN UPDATE SET 
                t.prd_end_dt = DATEADD(DAY, -1, s.new_end_dt);

            -- Change is_current
            UPDATE silver.crm_prd_info SET
                is_current = CASE WHEN prd_end_dt IS NULL THEN 1 ELSE 0 END;
            
            PRINT '--------------------------'
            PRINT CONCAT(@bronze_row, ' = ', @silver_inserted + @dupplicate_dropped + @quarantine_row + @unchange_skipped)

            -- Set new last_load to watermark
            UPDATE etl.watermark SET 
                last_load = COALESCE((SELECT MAX(load_date) FROM #prd_sub2), last_load)
            WHERE table_name = 'crm_prd_info'

            -- Insert dq_result
            INSERT INTO etl.dq_results (table_name, bronze_row, silver_inserted, quarantine_rows, duplicates_dropped, unchanged_skip, status)
            VALUES (
                'crm_prd_info',
                @bronze_row, 
                @silver_inserted, 
                @quarantine_row, 
                @dupplicate_dropped, 
                @unchange_skipped, 
                CASE WHEN @bronze_row = @silver_inserted + @quarantine_row + @dupplicate_dropped + @unchange_skipped THEN 'Pass' ELSE 'Fail' END
            )

            -- Insert data into quarantine table
            INSERT INTO quarantine.crm_prd_info (
                prd_id, prd_key, prd_nm, prd_cost, prd_line,
                prd_start_dt, load_date, source_file, dq_reason
            )
            SELECT
                prd_id, prd_key, prd_nm, prd_cost, prd_line, prd_start_dt, load_date, source_file,
                CASE
                    WHEN prd_id IS NULL THEN 'prd_id is null' 
                    WHEN prd_key IS NULL THEN 'prd_key is null'
                    WHEN prd_start_dt IS NULL THEN 'prd_start_dt is null'
                    WHEN prd_start_dt > GETDATE() THEN 'start date is in future'
                END AS dq_reason
            FROM #prd_sub2
            WHERE prd_id IS NULL 
                OR prd_key IS NULL
                OR prd_start_dt IS NULL 
                OR prd_start_dt > GETDATE()

            SET @end_time = GETDATE()

            PRINT '-----------------'
            PRINT CONCAT('Use: ', DATEDIFF(SECOND, @start_time, @end_time) , ' Seconds')

            IF @bronze_row != @silver_inserted + @dupplicate_dropped + @unchange_skipped + @quarantine_row
            BEGIN
                PRINT CONCAT('bronze not equal to all ', 'crm_prd_info ', @bronze_row, ' != ', @silver_inserted + @dupplicate_dropped + @unchange_skipped + @quarantine_row);
                THROW 50001, 'bronze not equal to all', 1;
            END
        COMMIT TRANSACTION 

        -- crm_sales_details
        BEGIN TRANSACTION
            PRINT '-----------------'
            PRINT 'crm_sales_details'

            -- Set variable value
            SET @start_time = GETDATE()
            SET @last_load = COALESCE((SELECT last_load FROM etl.watermark WHERE table_name = 'crm_sales_details'), '1900-01-01')
            SET @bronze_row = (SELECT COUNT(*) FROM bronze.crm_sales_details WHERE load_date > @last_load)

            -- Start cleaning data
            DROP TABLE IF EXISTS #sales_sub1
            SELECT
                sls_ord_num,
                sls_prd_key,
                sls_cust_id,
                CASE 
                    WHEN sls_order_dt =  0 OR LEN(sls_order_dt) != 8 THEN NULL
                    ELSE CAST(
                        CAST(sls_order_dt AS NVARCHAR) AS DATE
                    )
                END AS sls_order_dt,
                CASE 
                    WHEN sls_ship_dt = 0 OR LEN(sls_ship_dt) != 8 THEN NULL
                    ELSE CAST(
                        CAST(sls_ship_dt AS NVARCHAR) AS DATE
                    )
                END AS sls_ship_dt,
                CASE 
                    WHEN sls_due_dt = 0 OR LEN(sls_due_dt) != 8 THEN NULL
                    ELSE CAST(
                        CAST(sls_due_dt AS NVARCHAR) AS DATE
                    )
                END AS sls_due_dt,
                CASE 
                    WHEN sls_sales IS NULL OR sls_sales <= 0 OR sls_sales != sls_quantity * ABS(sls_price)
                        THEN sls_quantity * ABS(sls_price)
                    ELSE sls_sales
                END AS sls_sales,
                sls_quantity,
                CASE 
                    WHEN sls_price IS NULL OR sls_price <= 0
                        THEN sls_sales / NULLIF(sls_quantity, 0)
                    ELSE sls_price
                END AS sls_price,
                load_date,
                source_file,
                ROW_NUMBER() OVER(PARTITION BY sls_ord_num, sls_prd_key, sls_cust_id ORDER BY load_date DESC) AS rn
            INTO #sales_sub1
            FROM bronze.crm_sales_details
            WHERE load_date > @last_load

            -- Count unchange_row
            SET @unchange_skipped = (
                SELECT 
                    COUNT(*)
                FROM #sales_sub1 AS s
                JOIN silver.crm_sales_details AS t
                    ON s.sls_ord_num = t.sls_ord_num 
                    AND s.sls_prd_key = t.sls_prd_key
                    AND s.sls_cust_id = t.sls_cust_id
                    AND t.is_current = 1
                WHERE  s.sls_ord_num IS NOT NULL
                    AND s.rn = 1
                    AND NOT EXISTS (
                        SELECT s.sls_order_dt, s.sls_ship_dt, s.sls_due_dt, s.sls_sales, s.sls_quantity, s.sls_price
                        EXCEPT
                        SELECT t.sls_order_dt, t.sls_ship_dt, t.sls_due_dt, t.sls_sales, t.sls_quantity, t.sls_price
                    )
            )

            PRINT '----------------------------------------------------'
            PRINT 'Start change is_current and add valid_to to old data'

            -- Start change is_current add valid_to to old data
            MERGE INTO silver.crm_sales_details AS t
            USING (
                SELECT * 
                FROM #sales_sub1 
                WHERE rn = 1
                    AND sls_ord_num IS NOT NULL
                    AND sls_order_dt IS NOT NULL 
                    AND sls_ship_dt IS NOT NULL 
                    AND sls_due_dt IS NOT NULL
                    AND sls_order_dt <= sls_ship_dt 
                    AND sls_order_dt <= sls_due_dt
                    AND sls_ship_dt <= sls_due_dt
                    AND sls_order_dt <= GETDATE()
                    AND sls_ship_dt <= GETDATE()
                    AND sls_due_dt <= GETDATE()
            ) AS s
                ON s.sls_ord_num = t.sls_ord_num
                AND s.sls_prd_key = t.sls_prd_key
                AND s.sls_cust_id = t.sls_cust_id
            WHEN MATCHED AND t.is_current = 1
                AND EXISTS (
                    SELECT s.sls_order_dt, s.sls_ship_dt, s.sls_due_dt, s.sls_sales, s.sls_quantity, s.sls_price
                    EXCEPT
                    SELECT t.sls_order_dt, t.sls_ship_dt, t.sls_due_dt, t.sls_sales, t.sls_quantity, t.sls_price
                )
            THEN UPDATE SET
                t.is_current = 0,
                t.valid_to = DATEADD(SECOND, -1, s.load_date);

            SET @changed_row = @@ROWCOUNT
            PRINT '-------------'
            PRINT CONCAT('Changed: ', @changed_row, ' Rows')

            -- Insert new data into silver layer table
            PRINT '---------------------------------------------'
            PRINT 'Start insert new data into silver layer table'

            INSERT INTO silver.crm_sales_details (
                sls_ord_num, sls_prd_key, sls_cust_id, sls_order_dt, sls_ship_dt, sls_due_dt, sls_sales, sls_quantity, sls_price,
                valid_from, valid_to, is_current 
            )
            SELECT
                s.sls_ord_num, s.sls_prd_key, s.sls_cust_id, s.sls_order_dt, s.sls_ship_dt, s.sls_due_dt, s.sls_sales, s.sls_quantity, s.sls_price,
                s.load_date, NULL, 1
            FROM #sales_sub1 AS s
            LEFT JOIN silver.crm_sales_details AS t
                ON s.sls_ord_num = t.sls_ord_num
                AND s.sls_prd_key = t.sls_prd_key
                AND s.sls_cust_id = t.sls_cust_id
                AND t.is_current = 1
            WHERE s.rn = 1 
                AND t.sls_ord_num IS NULL
                AND s.sls_ord_num IS NOT NULL
                AND s.sls_order_dt IS NOT NULL 
                AND s.sls_ship_dt IS NOT NULL 
                AND s.sls_due_dt IS NOT NULL
                AND s.sls_order_dt <= s.sls_ship_dt 
                AND s.sls_order_dt <= s.sls_due_dt
                AND s.sls_ship_dt <= s.sls_due_dt
                AND s.sls_order_dt <= GETDATE()
                AND s.sls_ship_dt <= GETDATE()
                AND s.sls_due_dt <= GETDATE()

            SET @silver_inserted = @@ROWCOUNT
            SET @dupplicate_dropped = (
                SELECT 
                    COUNT(*) 
                FROM #sales_sub1 
                WHERE rn != 1 
                    AND sls_ord_num IS NOT NULL 
                    AND sls_order_dt IS NOT NULL 
                    AND sls_ship_dt IS NOT NULL 
                    AND sls_due_dt IS NOT NULL
                    AND sls_order_dt <= sls_ship_dt 
                    AND sls_order_dt <= sls_due_dt
                    AND sls_ship_dt <= sls_due_dt
                    AND sls_order_dt <= GETDATE()
                    AND sls_ship_dt <= GETDATE()
                    AND sls_due_dt <= GETDATE()
                )
            SET @quarantine_row = (
                SELECT 
                    COUNT(*) 
                FROM #sales_sub1 
                WHERE sls_ord_num IS NULL 
                OR sls_order_dt IS NULL 
                OR sls_ship_dt IS NULL 
                OR sls_due_dt IS NULL
                OR sls_order_dt > sls_ship_dt
                OR sls_order_dt > sls_due_dt
                OR sls_ship_dt > sls_due_dt
                OR sls_order_dt > GETDATE()
                OR sls_ship_dt > GETDATE()
                OR sls_due_dt > GETDATE()
            )

            PRINT '-----------------------'
            PRINT CONCAT(@bronze_row, ' = ', @silver_inserted + @unchange_skipped + @dupplicate_dropped + @quarantine_row)

            -- Update watermark
            UPDATE etl.watermark SET
                last_load = COALESCE((SELECT MAX(load_date) FROM #sales_sub1), last_load)
            WHERE table_name = 'crm_sales_details'

            -- insert dq_result
            INSERT INTO etl.dq_results (table_name, bronze_row, silver_inserted, quarantine_rows, duplicates_dropped, unchanged_skip, status)
            VALUES (
                'crm_sales_details',
                @bronze_row, 
                @silver_inserted, 
                @quarantine_row, 
                @dupplicate_dropped, 
                @unchange_skipped, 
                CASE WHEN @bronze_row = @silver_inserted + @quarantine_row + @dupplicate_dropped + @unchange_skipped THEN 'Pass' ELSE 'Fail' END
            )

            -- insert data in quarantine table
            INSERT INTO quarantine.crm_sales_details (
                sls_ord_num, sls_prd_key, sls_cust_id, sls_order_dt, sls_ship_dt, sls_due_dt, sls_sales, sls_quantity,
                sls_price, load_date, source_file, dq_reason
            )
            SELECT 
                sls_ord_num, sls_prd_key, sls_cust_id, sls_order_dt, sls_ship_dt, sls_due_dt, sls_sales, sls_quantity,
                sls_price, load_date, source_file,
                CASE 
                    WHEN sls_ord_num IS NULL THEN 'sls_ord_num is null'
                    WHEN sls_order_dt IS NULL THEN 'sls_order_dt is null'
                    WHEN sls_ship_dt IS NULL THEN 'sls_ship_dt is null'
                    WHEN sls_due_dt IS NULL THEN 'sls_due_dt is null'
                    WHEN sls_order_dt > GETDATE() THEN 'sls_order_dt is future'
                    WHEN sls_order_dt > sls_ship_dt THEN 'sls_order_dt came after sls_ship_dt'
                    WHEN sls_order_dt > sls_due_dt THEN 'sls_order_dt came after sls_due_dt'
                    WHEN sls_ship_dt > sls_due_dt THEN 'sls_ship_dt came after sls_due_dt'
                    WHEN sls_ship_dt > GETDATE() THEN 'sls_ship_dt is future'
                    WHEN sls_due_dt > GETDATE() THEN 'sls_due_dt is future'
                END AS dq_reason
            FROM #sales_sub1
            WHERE sls_ord_num IS NULL 
                OR sls_order_dt IS NULL 
                OR sls_ship_dt IS NULL 
                OR sls_due_dt IS NULL
                OR sls_order_dt > sls_ship_dt
                OR sls_order_dt > sls_due_dt
                OR sls_ship_dt > sls_due_dt
                OR sls_order_dt > GETDATE()
                OR sls_ship_dt > GETDATE()
                OR sls_due_dt > GETDATE()
            
            SET @end_time = GETDATE()
            PRINT '----------------------'
            PRINT CONCAT('Use: ', DATEDIFF(SECOND, @start_time, @end_time), ' Seconds')

            IF @bronze_row != @silver_inserted + @dupplicate_dropped + @unchange_skipped + @quarantine_row
            BEGIN
                PRINT CONCAT('bronze not equal to all ', 'crm_sales_details ', @bronze_row, ' != ', @silver_inserted + @dupplicate_dropped + @unchange_skipped + @quarantine_row);
                THROW 50001, 'bronze not equal to all', 1;
            END
        COMMIT TRANSACTION

        -- erp_cust_az12
        BEGIN TRANSACTION 
            PRINT 'erp_cust_az12'
            PRINT '-------------'

            -- Set a value for variable
            SET @start_time = GETDATE()
            SET @last_load = COALESCE((SELECT last_load FROM etl.watermark WHERE table_name = 'erp_cust_az12'), '1900-01-01')
            SET @bronze_row = (SELECT COUNT(*) FROM bronze.erp_cust_az12 WHERE load_date > @last_load)

            -- Start cleaning data
            PRINT 'Start Cleaning Data'
            PRINT '-------------------'

            DROP TABLE IF EXISTS #az12_sub1

            SELECT 
                CASE 
                    WHEN TRIM(cid) LIKE 'NAS%' THEN SUBSTRING(cid, 4, LEN(cid))
                    ELSE TRIM(cid)
                END AS cid,
                CASE 
                    WHEN bdate > GETDATE() OR bdate < '1926-01-01' THEN NULL
                    ELSE bdate
                END AS bdate,
                CASE 
                    WHEN TRIM(UPPER(gen)) IN ('M', 'MALE') THEN 'Male'
                    WHEN TRIM(UPPER(gen)) IN ('F', 'FEMALE') THEN 'Female'
                    ELSE 'n/a'
                END AS gen,
                load_date,
                source_file
            INTO #az12_sub1
            FROM bronze.erp_cust_az12
            WHERE load_date > @last_load

            DROP TABLE IF EXISTS #az12_sub2

            SELECT 
                cid, bdate, gen, load_date, source_file,
                ROW_NUMBER() OVER(PARTITION BY cid ORDER BY load_date DESC) AS rn
            INTO #az12_sub2
            FROM #az12_sub1

            -- Count unchanged_row
            SET @unchange_skipped = (
                SELECT COUNT(*)
                FROM #az12_sub2 AS s
                JOIN silver.erp_cust_az12 AS t
                    ON s.cid = t.cid
                WHERE s.rn = 1
                    AND t.is_current = 1
                    AND NOT EXISTS (
                        SELECT s.cid, s.bdate, s.gen
                        EXCEPT 
                        SELECT t.cid, t.bdate, t.gen
                    )
            )

            -- Add a valid_to and change is current
            PRINT 'Add a valid_to and change is_current'
            PRINT '------------------------------------'

            MERGE INTO silver.erp_cust_az12 AS t
            USING (SELECT * FROM #az12_sub2 WHERE rn = 1 AND cid IS NOT NULL) AS s
                ON t.cid = s.cid
            WHEN MATCHED AND t.is_current = 1
                AND EXISTS (
                    SELECT s.cid, s.bdate, s.gen
                    EXCEPT
                    SELECT t.cid, t.bdate, t.gen
                )
            THEN UPDATE SET
                t.is_current = 0,
                t.valid_to = DATEADD(SECOND, -1,  s.load_date);

            SET @changed_row = @@ROWCOUNT

            PRINT CONCAT('Changed: ', @changed_row, ' Rows')
            PRINT '-----------------------'

            -- Inserted new data into silver layer table
            INSERT INTO silver.erp_cust_az12 (
                cid, bdate, gen, valid_from, valid_to, is_current
            )
            SELECT 
                s.cid, s.bdate, s.gen, s.load_date, NULL, 1
            FROM #az12_sub2 AS s
            LEFT JOIN silver.erp_cust_az12 AS t
                ON s.cid = t.cid
                AND t.is_current = 1
            WHERE t.cid IS NULL
                AND s.cid IS NOT NULL
                AND s.rn = 1

            SET @silver_inserted = @@ROWCOUNT
            SET @dupplicate_dropped = (
                SELECT COUNT(*)
                FROM #az12_sub2
                WHERE rn != 1 
                    AND cid IS NOT NULL
            )
            SET @quarantine_row = (
                SELECT COUNT(*) 
                FROM #az12_sub2
                WHERE cid IS NULL
            )
            
            PRINT CONCAT('Inserted: ', @silver_inserted, ' Rows')
            PRINT CONCAT(@bronze_row, ' = ', @silver_inserted + @unchange_skipped + @dupplicate_dropped + @quarantine_row)
            PRINT '---------------------------'

            -- Update watermark
            UPDATE etl.watermark SET
                last_load = COALESCE((SELECT MAX(load_date) FROM #az12_sub2), last_load)
            WHERE table_name = 'erp_cust_az12'

            -- Insert dq_result
            INSERT INTO etl.dq_results (table_name, bronze_row, silver_inserted, quarantine_rows, duplicates_dropped, unchanged_skip, status)
            VALUES (
                'erp_cust_az12',
                @bronze_row, 
                @silver_inserted, 
                @quarantine_row, 
                @dupplicate_dropped, 
                @unchange_skipped, 
                CASE WHEN @bronze_row = @silver_inserted + @quarantine_row + @dupplicate_dropped + @unchange_skipped THEN 'Pass' ELSE 'Fail' END
            )

            -- Insert data into quarantine table
            INSERT INTO quarantine.erp_cust_az12 (
                cid, bdate, gen, load_date, source_file, dq_reason   
            )
            SELECT
                cid, bdate, gen, load_date, source_file,
                CASE
                    WHEN cid IS NULL THEN 'cid is null'
                END AS dq_reason
            FROM #az12_sub2
            WHERE cid IS NULL

            SET @end_time = GETDATE()

            PRINT CONCAT('Used: ', DATEDIFF(SECOND, @start_time, @end_time), ' Seconds')
            PRINT '---------------------------------'

            IF @bronze_row != @silver_inserted + @dupplicate_dropped + @unchange_skipped + @quarantine_row
            BEGIN
                PRINT CONCAT('bronze not equal to all ', 'erp_cust_az12 ', @bronze_row, ' != ', @silver_inserted + @dupplicate_dropped + @unchange_skipped + @quarantine_row);
                THROW 50001, 'bronze not equal to all', 1;
            END
        COMMIT TRANSACTION 

        -- erp_loc_a101
        BEGIN TRANSACTION 
            PRINT 'erp_loc_a101'
            PRINT '------------'
            
            -- Set value for variable
            SET @start_time = GETDATE()
            SET @last_load = COALESCE((SELECT last_load FROM etl.watermark WHERE table_name = 'erp_loc_a101'), '1900-01-01')
            SET @bronze_row = (SELECT COUNT(*) FROM bronze.erp_loc_a101 WHERE load_date > @last_load)

            -- Start cleaning data
            PRINT 'Start Cleaning Data'
            PRINT '-------------------'

            DROP TABLE IF EXISTS #loc_sub1

            SELECT
                REPLACE(cid, '-', '') AS cid,
                CASE
                    WHEN TRIM(UPPER(cntry)) IN ('USA', 'UNITED STATES', 'US') THEN 'United States'
                    WHEN TRIM(UPPER(cntry)) IN ('DE', 'GERMANY') THEN 'Germany'
                    WHEN TRIM(UPPER(cntry)) = '' OR TRIM(UPPER(cntry)) IS NULL THEN 'n/a'
                    ELSE TRIM(cntry)
                END AS cntry,
                load_date,
                source_file,
                ROW_NUMBER() OVER(PARTITION BY REPLACE(cid, '-', '') ORDER BY load_date DESC) AS rn
            INTO #loc_sub1
            FROM bronze.erp_loc_a101
            WHERE load_date > @last_load

            -- Count unchange
            SET @unchange_skipped = (
                SELECT COUNT(*)
                FROM #loc_sub1 AS s
                JOIN silver.erp_loc_a101 AS t
                    ON s.cid = t.cid
                WHERE rn = 1
                    AND t.is_current = 1
                    AND NOT EXISTS (
                        SELECT s.cid, s.cntry
                        EXCEPT 
                        SELECT t.cid, t.cntry
                    )
            )
            
            -- Add valid_to and change is_current
            PRINT 'Add valid_to and change is_current'
            PRINT '----------------------------------'

            MERGE INTO silver.erp_loc_a101 AS t
            USING (SELECT * FROM #loc_sub1 WHERE rn = 1 AND cid IS NOT NULL AND cntry != 'n/a') AS s
                ON s.cid = t.cid
            WHEN MATCHED AND t.is_current = 1
                AND EXISTS (
                    SELECT s.cid, s.cntry
                    EXCEPT 
                    SELECT t.cid, t.cntry
                )
            THEN UPDATE SET
                t.is_current = 0,
                t.valid_to = DATEADD(SECOND, -1, s.load_date);

            SET @changed_row = @@ROWCOUNT
            PRINT CONCAT('Changed: ', @changed_row, ' Rows')

            -- Insert data into silver layer table
            PRINT 'Start insert data into silver layer table'
            PRINT '-----------------------------------------'

            INSERT INTO silver.erp_loc_a101 (cid, cntry, valid_from, valid_to, is_current)
            SELECT
                s.cid, s.cntry, s.load_date, NULL, 1
            FROM #loc_sub1 AS s
            LEFT JOIN silver.erp_loc_a101 AS t
                ON s.cid = t.cid
                AND t.is_current = 1
            WHERE rn = 1
                AND t.cid IS NULL
                AND s.cid IS NOT NULL 
                AND s.cntry != 'n/a' 

            SET @silver_inserted = @@ROWCOUNT
            SET @dupplicate_dropped = (
                SELECT COUNT(*)
                FROM #loc_sub1
                WHERE rn != 1
                    AND cid IS NOT NULL 
                    AND cntry != 'n/a'
            )
            SET @quarantine_row = (
                SELECT COUNT(*)
                FROM #loc_sub1
                WHERE cid IS NULL
                    OR cntry = 'n/a'
            )

            PRINT CONCAT('Inserted: ', @silver_inserted, ' Rows')
            PRINT CONCAT(@bronze_row ,' = ', @silver_inserted + @unchange_skipped + @dupplicate_dropped + @quarantine_row)
            PRINT '------------------------------------------'

            -- Update WaterMark
            UPDATE etl.watermark SET
                last_load = COALESCE((SELECT MAX(load_date) FROM #loc_sub1), last_load)
            WHERE table_name = 'erp_loc_a101'

            -- Insert dq_result
            INSERT INTO etl.dq_results (table_name, bronze_row, silver_inserted, quarantine_rows, duplicates_dropped, unchanged_skip, status)
            VALUES (
                'erp_loc_a101',
                @bronze_row, 
                @silver_inserted, 
                @quarantine_row, 
                @dupplicate_dropped, 
                @unchange_skipped, 
                CASE WHEN @bronze_row = @silver_inserted + @quarantine_row + @dupplicate_dropped + @unchange_skipped THEN 'Pass' ELSE 'Fail' END
            )

            IF @bronze_row != @silver_inserted + @dupplicate_dropped + @unchange_skipped + @quarantine_row
            BEGIN
                PRINT CONCAT('bronze not equal to all ', 'erp_loc_a101 ', @bronze_row, ' != ', @silver_inserted + @dupplicate_dropped + @unchange_skipped + @quarantine_row);
                THROW 50001, 'bronze not equal to all', 1;
            END;

            -- Insert data into quarantine table
            INSERT INTO quarantine.erp_loc_a101 (
                cid, cntry, load_date, source_file, dq_reason
            )
            SELECT
                cid, cntry, load_date, source_file,
                CASE 
                    WHEN cid IS NULL THEN 'cid is null'
                    WHEN cntry = 'n/a' THEN 'cntry is null'
                END AS dq_reason
            FROM #loc_sub1 
            WHERE cid IS NULL
                OR cntry = 'n/a'
            SET @end_time = GETDATE()

            PRINT CONCAT('Used: ', DATEDIFF(SECOND, @start_time, @end_time), ' Seconds')
            PRINT '----------------------------'
        COMMIT TRANSACTION

        -- erp_px_cat_g1v2
        BEGIN TRANSACTION
            PRINT 'erp_px_g1v2'
            PRINT '-----------'

        -- Set value for variable
        SET @start_time = GETDATE()
        SET @last_load = COALESCE((SELECT last_load FROM etl.watermark WHERE table_name = 'erp_px_cat_g1v2'), '1900-01-01')
        SET @bronze_row = ISNULL((SELECT COUNT(*) FROM bronze.erp_px_cat_g1v2 WHERE load_date > @last_load), 0)

        -- Start cleaning data
        PRINT 'Start Cleaning Data'
        PRINT '-------------------'
        
        DROP TABLE IF EXISTS #px_sub1

        SELECT
            id, cat, subcat, maintenance, load_date, source_file,
            ROW_NUMBER() OVER(PARTITION BY id ORDER BY load_date DESC) AS rn
        INTO #px_sub1
        FROM bronze.erp_px_cat_g1v2
        WHERE load_date > @last_load

        -- Cunt Unchanged
        SET @unchange_skipped = (
            SELECT COUNT(*)
            FROM #px_sub1 AS s
            JOIN silver.erp_px_cat_g1v2 AS t
                ON s.id = t.id
                AND t.is_current = 1
            WHERE s.id IS NOT NULL
                AND s.rn = 1
                AND NOT EXISTS (
                    SELECT s.id, s.cat, s.subcat, s.maintenance
                    EXCEPT
                    SELECT t.id, t.cat, t.subcat, t.maintenance
                )
        )

        -- Add valid_to and change is_current to old data
        PRINT 'Add valid_to and change is_current'
        PRINT '----------------------------------'

        MERGE INTO silver.erp_px_cat_g1v2 AS t
        USING (SELECT * FROM #px_sub1 WHERE rn = 1) AS s
            ON t.id = s.id
        WHEN MATCHED AND t.is_current = 1
            AND EXISTS (
                SELECT s.id, s.cat, s.subcat, s.maintenance
                EXCEPT
                SELECT t.id, t.cat, t.subcat, t.maintenance
            )
        THEN UPDATE SET
            t.is_current = 0,
            t.valid_to = DATEADD(SECOND, -1, s.load_date);
        
        SET @changed_row = @@ROWCOUNT

        PRINT CONCAT('Changed: ', @changed_row, ' Rows')

        -- Start insert data into silver layer table
        PRINT 'Start insert data into silver.erp_px_cat_g1v2'
        PRINT '---------------------------------------------'

        INSERT INTO silver.erp_px_cat_g1v2 (
            id, cat, subcat, maintenance, valid_from, valid_to, is_current
        )
        SELECT
            s.id, s.cat, s.subcat, s.maintenance, s.load_date, NULL, 1
        FROM #px_sub1 AS s
        LEFT JOIN silver.erp_px_cat_g1v2 AS t
            ON s.id = t.id
            AND t.is_current = 1
        WHERE t.id IS NULL
            AND s.id IS NOT NULL
            AND s.rn = 1;

        SET @silver_inserted = @@ROWCOUNT
        SET @dupplicate_dropped = (
            SELECT COUNT(*)
            FROM #px_sub1
            WHERE rn != 1
                AND id IS NOT NULL
        )
        SET @quarantine_row = (
            SELECT COUNT(*) 
            FROM #px_sub1
            WHERE id IS NULL
        )

        PRINT CONCAT('Inserted: ', @silver_inserted, ' Rows')
        PRINT CONCAT(@bronze_row, ' = ', @silver_inserted + @unchange_skipped + @dupplicate_dropped + @quarantine_row)
        PRINT '--------------------------------'
        
        -- Update watermark
        UPDATE etl.watermark SET
            last_load = COALESCE((SELECT MAX(load_date) FROM #px_sub1), last_load)
        WHERE table_name = 'erp_px_cat_g1v2';

        -- Insert dq_result
        INSERT INTO etl.dq_results (table_name, bronze_row, silver_inserted, quarantine_rows, duplicates_dropped, unchanged_skip, status)
        VALUES (
            'erp_px_cat_g1v2',
            @bronze_row, 
            @silver_inserted, 
            @quarantine_row, 
            @dupplicate_dropped, 
            @unchange_skipped, 
            CASE WHEN @bronze_row = @silver_inserted + @quarantine_row + @dupplicate_dropped + @unchange_skipped THEN 'Pass' ELSE 'Fail' END
        );

        -- Insert quarantine row
        INSERT INTO quarantine.erp_px_cat_g1v2 (
            id, cat, subcat, maintenance, load_date, source_file, dq_reason  
        )
        SELECT
            id, cat, subcat, maintenance, load_date, source_file,
            CASE WHEN id IS NULL THEN 'id is null' END AS dq_reason
        FROM #px_sub1
        WHERE id IS NULL;

        SET @end_time = GETDATE()
        SET @whole_end_time = GETDATE()
        
        PRINT CONCAT('Used: ', DATEDIFF(SECOND, @start_time, @end_time), ' Seconds')
        PRINT '----------------------------'
        PRINT CONCAT('Whole Process Used: ', DATEDIFF(SECOND, @whole_start_time, @whole_end_time), ' Seconds')
        IF @bronze_row != @silver_inserted + @dupplicate_dropped + @unchange_skipped + @quarantine_row
        BEGIN
            PRINT CONCAT('bronze not equal to all ', 'erp_px_cat_g1v2 ', @bronze_row, ' != ', @silver_inserted + @dupplicate_dropped + @unchange_skipped + @quarantine_row);
            THROW 50001, 'bronze not equal to all', 1;
        END
        COMMIT TRANSACTION
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION
            PRINT '================================='
            PRINT 'ERROR DURING LOADING SILVER LAYER'
            PRINT 'Error Message: ' + ERROR_MESSAGE()
            PRINT 'ERROR Number: ' + CAST(ERROR_NUMBER() AS NVARCHAR)
            PRINT 'ERROR Line: ' + CAST(ERROR_LINE() AS NVARCHAR)
            PRINT '================================='
        ;THROW
    END CATCH
END
