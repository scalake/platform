"""The queries of TPC-H on files."""

import re

TABLES = "customer lineitem nation orders part partsupp region supplier".split()


def on_files(text, folder):
    """Reads the tables from files."""
    name = re.compile(rf"(?<!as )\b({'|'.join(TABLES)})\b(\s+(?:as\s+)?(?:n[12]|l[123])\b)?", re.I)
    file = lambda m: f"'{folder}/{m[1]}.parquet' {m[2] or 'as ' + m[1]}"
    return re.sub(r"\bFROM\b.*?(?=\bWHERE\b|\bGROUP BY\b|\bORDER BY\b|$)", lambda m: name.sub(file, m[0]), text, flags=re.S | re.I)
