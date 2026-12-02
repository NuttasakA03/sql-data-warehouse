import pandas as pd
import urllib.parse
from sqlalchemy import create_engine, text
from pathlib import Path
import logging
import time
from datetime import datetime
import os
from dotenv import load_dotenv

#load .env
load_dotenv()
pwd = os.getenv("MSSQL_SA_PASSWORD")

# Setup Logger
logger = logging.getLogger(__name__)

def configure_logging():
    log_dir = Path(__file__).resolve().parents[3] / "logs"
    log_dir.mkdir(exist_ok = True)

    logging.basicConfig(
        level = logging.INFO,
        format = "%(asctime)s:%(levelname)-8s:%(name)s:%(message)-3s",
        handlers = [
            logging.FileHandler(log_dir / "bronze.log", encoding = "utf-8"),
            logging.StreamHandler()
        ]
    )

    logging.getLogger("sqlalchemy.engine").setLevel(logging.WARNING)

def main():
    configure_logging()

    #Connect to Database
    obdc = (
        "DRIVER={ODBC DRIVER 17 for SQL Server};"
        "SERVER=localhost,1433;"
        "DATABASE=DataWareHouse;"
        "UID=sa;"
        f"PWD={pwd};"
        "TrustServerCertificate=yes;"
    )

    engine = create_engine(
        "mssql+pyodbc:///?odbc_connect=" + urllib.parse.quote_plus(obdc)
    )

    # Prepare Files Ptry:
    data_dir = Path(__file__).resolve().parents[3]/"datasets"
    last_load = datetime.now()

    with engine.connect() as conn:
        file_list = conn.execute(
            text("SELECT source_file FROM etl.load_log")
        ).scalars().all()
    for file in sorted(data_dir.rglob('*.csv')):
        short_path = Path('datasets') / file.relative_to(data_dir)
        source_path = short_path.as_posix()
        # add table name from file name
        table_name = file.stem.lower()
        # get a parent folder 
        parent_folder = file.parent.name.lower()
        source = parent_folder.removeprefix('source_')
        # add a full table name
        name = f'{source}_{table_name}'

        print(f'{short_path} -> source = {source}, table = {table_name}')

        if source_path in file_list:
            print (f'Already load {short_path} in table')
        else:
            df = pd.read_csv(file, sep = ',')
            print('-' * 60)
            print(f'Loading {short_path} into bronze.{source}{table_name}')
        
            # add last_load and source file to df
            df['load_date'] = last_load
            df['source_file'] = source_path

            with engine.begin() as conn:
                df.to_sql(
                    name = name,
                    schema = 'bronze',
                    con = conn,
                    if_exists = 'append',
                    index = False,
                )

                conn.execute(
                    text('''
                        INSERT INTO etl.load_log (source_file)
                        VALUES (:file_path)
                    '''),
                    {
                        'file_path': source_path
                    }
                )

                row_count = conn.execute(
                    text(f'''
                        SELECT COUNT(*) FROM bronze.{source}_{table_name}
                        WHERE load_date = :load_date
                    '''),
                    {'load_date': last_load},
                ).scalar()
            
            print(f'{table_name} | append: {row_count} Rows')

if __name__ == "__main__":
    main()
