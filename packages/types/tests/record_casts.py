"""Records what DuckDB answers for every pair of scalar types, as casts.tsv:
from, to, input text, result text. `!unsupported` is a pair DuckDB has no cast
for, `!error` a value it refuses.
"""

from pathlib import Path

import duckdb

TARGET = Path(__file__).parent / "casts.tsv"
ZONE = "America/New_York"

SMALL = ["0", "1", "-1", "2", "42"]
INPUTS = {
    "BOOLEAN": ["true", "false"],
    "TINYINT": SMALL + ["127", "-128"],
    "SMALLINT": SMALL + ["128", "255", "32767", "-32768"],
    "INTEGER": SMALL + ["65535", "16777217", "2147483647", "-2147483648"],
    "BIGINT": SMALL + ["4294967295", "9007199254740993", "9223372036854775807", "-9223372036854775808"],
    "UTINYINT": ["0", "1", "42", "127", "128", "255"],
    "USMALLINT": ["0", "1", "42", "256", "65535"],
    "UINTEGER": ["0", "1", "42", "65536", "4294967295"],
    "UBIGINT": ["0", "1", "42", "4294967296", "18446744073709551615"],
    "FLOAT": ["0", "-0.0", "1", "-1", "0.1", "0.5", "1.5", "2.5", "-2.5", "16777216", "3.4028235e38", "1e-45", "1e15", "1e16", "1e-4", "1e-5", "nan", "inf", "-inf"],
    "DOUBLE": ["0", "-0.0", "1", "-1", "0.1", "0.3", "0.49999999999999994", "0.5", "1.5", "2.5", "-0.4", "-2.5", "127.5", "255.4", "255.5", "1.005", "0.125", "-1234.565", "99999999.99", "123456789.123", "9007199254740993", "9.3e18", "1.8446744073709552e19", "1e15", "1e16", "1e22", "1e37", "1e39", "1.7976931348623157e308", "5e-324", "1e-4", "1e-5", "nan", "inf", "-inf"],
    "DECIMAL(4,1)": ["0", "0.4", "0.5", "1.5", "2.5", "-2.5", "-0.5", "127.5", "999.9", "-999.9"],
    "DECIMAL(10,2)": ["0", "0.01", "0.05", "-0.05", "12.35", "12.34", "255.50", "99999999.99", "-99999999.99"],
    "DECIMAL(38,0)": ["0", "7", "-7", "9223372036854775808", "18446744073709551616", "99999999999999999999999999999999999999"],
    "VARCHAR": [
        "", " ", "x", "true", "FALSE", "t", "f", "yes", "no", "y", "n", "1", "0", "2", "-1", "+5", " 12 ", "007", "1.5", "-0.05",
        "1.005", "12.345", ".5", "5.", "1e3", "1E-2", "1e400", "1e-400", "0x1F", "1_000", "300", "99999999999", "18446744073709551616", "nan", "NaN", "inf", "-Infinity", "--1", "1 2",
        "2024-02-29", "2023-02-29", "2024-2-9", "2024-13-01", "0001-01-01", "9999-12-31", " 2024-01-02 ", "2024/01/02", "20240102",
        "00:00:00", "13:14:15", "13:14:15.123456", "13:14:15.1234567", "1:2:3", "13:14", "24:00:00", "23:59:60", "25:00:00",
        "2024-02-29 13:14:15", "2024-02-29T13:14:15.5", "2024-02-29 13:14", "2024-02-29 13:14:15Z", "2024-02-29 13:14:15+02", "2024-02-29 13:14:15-05:30",
        "2024-02-29 13:14:15 Europe/Zurich", "2024-03-10 02:30:00", "2024-11-03 01:30:00", "2024-02-29 24:00:00",
        "1 year", "2 years 3 months", "-1 month 1 day", "3 days 04:05:06", "1 week", "90 minutes", "1.5 seconds", "1.5 days", "250 milliseconds", "-00:00:01", "1 day -01:00:00", "1 parsec",
        "café", "\\x41", "a\\b", "漢",
    ],
    "BLOB": ["", "abc", "\\x00\\xFF", "a b", "\\x5C", "\\x27\\x22"],
    "DATE": ["0001-01-01", "1582-10-10", "1969-12-31", "1970-01-01", "2024-02-29", "2024-03-10", "9999-12-31"],
    "TIME": ["00:00:00", "13:14:15", "13:14:15.5", "23:59:59.999999", "01:02:03.000001"],
    "TIMESTAMP": ["0001-01-02 00:00:00", "1969-12-31 23:59:59.999999", "1970-01-01 00:00:00", "2024-02-29 13:14:15.25", "2024-03-10 02:30:00", "2024-11-03 01:30:00", "2024-07-01 12:00:00", "9999-12-30 00:00:00"],
    "TIMESTAMP WITH TIME ZONE": ["1970-01-01 00:00:00+00", "2024-02-29 13:14:15.25+00", "2024-07-01 03:00:00+00", "2024-03-10 07:00:00+00", "2024-11-03 05:30:00+00", "2024-11-03 06:30:00+00", "1880-01-01 00:00:00+00"],
    "INTERVAL": ["00:00:00", "1 year", "14 months", "-1 month 1 day -00:00:01", "400 days", "100:00:00.5", "-2 years -1 month", "1 day", "-1 day", "00:00:00.000001"],
}


def record():
    db = duckdb.connect()
    db.execute(f"SET TimeZone='{ZONE}'")

    def ask(expression, value):
        try:
            return db.execute(f"SELECT CAST({expression} AS VARCHAR)", [value]).fetchone()[0]
        except (duckdb.NotImplementedException, duckdb.BinderException):
            return "!unsupported"
        except duckdb.Error as error:
            return "!unsupported" if "Unimplemented type for cast" in str(error) else "!error"

    lines = [f"# DuckDB {duckdb.__version__}, TimeZone {ZONE}. Written by record_casts.py."]
    for source, values in INPUTS.items():
        for value in values:
            assert ask(f"CAST(? AS {source})", value)[0:1] != "!", (source, value)
            for target in INPUTS:
                result = ask(f"CAST(CAST(? AS {source}) AS {target})", value)
                # Lists follow the scalar rules, so nested casts need no rows of their own
                nested = ask(f"CAST([CAST(? AS {source})] AS {target}[])[1]", value)
                assert nested == result, (source, target, value, result, nested)
                assert result is not None and "\t" not in result and "\n" not in result
                lines.append("\t".join((source, target, value, result)))
    return "\n".join(lines) + "\n"


if __name__ == "__main__":
    TARGET.write_text(record())
    print(TARGET, len(TARGET.read_text().splitlines()))
