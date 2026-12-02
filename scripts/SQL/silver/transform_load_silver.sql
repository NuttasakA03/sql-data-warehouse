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

            DROP TABLE IF EXISTS #sub1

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
            INTO #sub1 
            FROM bronze.crm_cust_info
            WHERE load_date > @last_load 
            
            PRINT '------------------------------------------------'
            PRINT 'Start change is_current and valid_to to old data'
            PRINT '------------------------------------------------'

            -- count unchange_row
            SET @unchange_skipped = (
                SELECT 
                    COUNT(*)
                FROM #sub1 AS s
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
            USING (SELECT * FROM #sub1 WHERE rn = 1 AND cst_id IS NOT NULL AND cst_key IS NOT NULL) AS s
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
            FROM #sub1 AS s
            LEFT JOIN silver.crm_cust_info AS t
              ON t.cst_key = s.cst_key AND t.is_current = 1
            WHERE t.cst_key IS NULL AND s.rn = 1 AND s.cst_id IS NOT NULL AND s.cst_key IS NOT NULL

            SET @silver_inserted = @@ROWCOUNT
            SET @dupplicate_dropped = (SELECT COUNT(*) FROM #sub1 WHERE rn != 1 AND cst_key IS NOT NULL AND cst_id IS NOT NULL)
            SET @quarantine_row = (SELECT COUNT(*) FROM #sub1 WHERE cst_id IS NULL OR cst_key IS NULL)

            PRINT CONCAT('Inserted: ', @silver_inserted, ' Rows')
            PRINT CONCAT(@bronze_row, ' = ', @silver_inserted + @dupplicate_dropped + @quarantine_row + @unchange_skipped)

            -- Update watermark so next times it don't inserted data that it already have
            UPDATE etl.watermark SET
                last_load = COALESCE((SELECT MAX(load_date) FROM #sub1), last_load)
            WHERE table_name = 'crm_cust_info'

            -- Insert a result check into dq_results which bronze_row should = to += all_rows except bronze 
            INSERT INTO etl.dq_results (table_name, bronze_row, silver_inserted, quarantine_rows, dupplicates_dropped, unchanged_skip, status)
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
        COMMIT TRANSACTION

        -- Start doing crm_prd_info
        BEGIN TRANSACTION
            PRINT '------------'
            PRINT 'crm_prd_info'

            -- Set variable
            SET @last_load = COALESCE((SELECT MAX(load_date) FROM etl.watermark WHERE table_name = 'crm_prd_info'), '1900-01-01')
            SET @start_time = GETDATE()
            SET @bronze_row = (SELECT COUNT(*) FROM bronze.crm_prd_info WHERE load_date > @last_load)

            DROP TABLE IF EXISTS #sub1
            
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
                END AS prd_line,
                CAST(prd_start_dt AS DATE) AS prd_start_dt,
                ROW_NUMBER() OVER(PARTITION BY prd_id ORDER BY load_date) AS rn
            INTO #sub1
            FROM bronze.crm_prd_info
            WHERE load_date > @last_load
            
            PRINT '------------------------------------------------'
            PRINT 'Start change is_current and valid_to to old data'
            PRINT '------------------------------------------------'

            -- Count unchange_row
            SET @unchange_skipped = (
                SELECT 
                    COUNT(*)
                FROM #sub1 AS s
                JOIN silver.crm_prd_info AS t
                    ON t.prd_key = s.prd_key 
                    AND t.is_current = 1
                WHERE s.rn = 1 AND s.prd_id IS NOT NULL
                    AND NOT EXISTS (SELECT s.prd_nm, s.prd_cost, s.prd_line, s.prd_start_dt
                                  EXCEPT
                                  SELECT t.prd_nm, t.prd_cost, t.prd_line, t.prd_start_st)
            )

            -- Start change is_current and add valid_to to old data
            MERGE INTO silver.crm_prd_info AS t
            USING (SELECT * FROM #sub1 WHERE prd_id IS NOT NULL AND prd_key IS NOT NULL AND rn = 1) AS s
                ON s.prd_key = t.prd_key
            WHEN MATCHED AND t.is_current = 1
                AND EXISTS (SELECT s.prd_nm, s.prd_cost, s.prd_line, s.prd_start_dt
                            EXCEPT
                            SELECT t.prd_nm, t.prd_cost, t.prd_line, t.prd_start_dt
                )
            THEN UPDATE SET
                t.is_current = 0
                t.valid_to = DATEADD(SECOND, -1, s.load_date);

            SET @changed_row = @@ROWCOUNT
            PRINT CONCAT('Changed: ', @changed_row, ' Rows')

            PRINT '----------------------------------------------'
            PRINT 'Start insert new data into silver.crm_prd_info'
            PRINT '----------------------------------------------'
            
            -- Start insert data into silver layer table
            INSERT INTO silver.crm_prd_info (
                prd_id, cat_id, prd_key, prd_nm, prd_cost, prd_line, prd_start_dt, load_date, source_file, valid_from, valid_to, is_current
            )
            SELECT
                s.prd_id, s.cat_id, s.prd_key, s.prd_nm, s.prd_cost, s.prd_start_dt, s.load_date, s.source_file, s.load_date, NULL, 1
            FROM #sub1 AS s
            LEFT JOIN silver.crm_prd_info AS t
                ON s.prd_key = t.prd_key AND t.is_current = 1
            WHERE t.prd_key IS NULL AND s.prd_id IS NOT NULL AND s.prd_key IS NOT NULL AND s.rn = 1

            SET @silver_inserted = @@ROWCOUNT
            SET @dupplicate_dropped = (SELECT COUNT(*) FROM #sub1 WHERE rn != 1 AND prd_id IS NOT NULL AND prd_key IS NOT NULL)
            SET @quarantine_row = (SELECT COUNT(*) FROM #sub1 WHERE prd_id IS NULL OR prd_key IS NULL)

            PRINT CONCAT('Inserted: ', @silver_inserted, ' Rows')
            PRINT CONCAT(@bronze_row, ' = ', @silver_inserted + @dupplicate_dropped + @quarantine_row + @unchange_skipped)

            -- Calculate prd_end_dt
            DROP TABLE IF EXISTS #sub2

            SELECT
                prd_id, prd_key, prd_start_dt,
                LEAD(prd_start_dt) OVER(PARTITION BY prd_id, prd_key ORDER BY load_date) AS new_end_dt
            INTO #sub2
            FROM silver.crm_prd_info

            MERGE INTO silver.crm_prd_info AS t
            USING (SELECT * FROM #sub2)
                ON prd_key = prd_key AND prd_id = prd_id AND prd_start_dt = prd_start_dt
            WHEN MATCHED AND t.is_current = 1 
                AND ISNULL(t.prd_end_dt, '9999-01-01') != ISNULL(s.new_end_dt, '9999-01-01')
            THEN UPDATE SET 
                t.prd_end_dt = DATEADD(DAY, -1, s.new_end_dt)
            
            -- Set new last_load to watermark
            UPDATE etl.watermark SET 
                last_load = COALESCE((SELECT MAX(load_date) FROM #sub1), last_load)
            WHERE table_name = 'crm_prd_info'

            -- Insert dq_result
            INSERT INTO etl.dq_results (table_name, bronze_row, silver_inserted, quarantine_rows, dupplicates_dropped, unchanged_skip, status)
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
                prd_start_dt, load_date, source_file
            )
            SELECT
                prd_id, prd_key, prd_nm, prd_cost, prd_line, prd_start_dt, load_date, source_file,
                CASE
                    WHEN prd_id IS NULL THEN 'prd_id is null' 
                    WHEN prd_key IS NULL THEN 'prd_key is null'
                END AS dq_reason
            FROM bronze.crm_prd_info
            WHERE prd_id IS NULL 
                OR prd_key IS NULL

            SET @end_time = GETDATE()

            PRINT CONCAT('Use: ', DATEDIFF(SECOND, @start_time, @end_time) , ' Seconds')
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
