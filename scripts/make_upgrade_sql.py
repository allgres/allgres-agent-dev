#!/usr/bin/env python3
"""Write the script that `ALTER EXTENSION allgres UPDATE` runs (docs/upgrading.md).

  scripts/make_upgrade_sql.py           write sql/allgres--<released>--<this>.sql
  scripts/make_upgrade_sql.py --check   exit 1 when the committed one is out of date

The released version's installation script is kept in tests/upgrade/. The new
one is put together from src/lib.rs, which names the files and their order. The
upgrade holds, in the order a new installation runs them, the statements that
the released script does not have, and every GRANT and REVOKE. What those cannot
do (change a table that exists, move roles) is written by hand in
sql/upgrade/<released>--<this>.before.sql and .after.sql.
scripts/upgrade_test.sh checks that the result is the same as a new installation.
"""
import gzip
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
RELEASED = "0.1.0-alpha.3"

TOKEN = re.compile(
    r"""--[^\n]*
      | /\*.*?\*/
      | (?P<dollar>\$(?:[A-Za-z_]\w*)?\$).*?(?P=dollar)
      | [eE]'(?:[^'\\]|\\.|'')*'
      | '(?:[^']|'')*'
      | "(?:[^"]|"")*"
      | \w+
      | ;
      | .""",
    re.S | re.X,
)


def statements(sql):
    """(key, text) of each statement. The key is the statement without the
    comments and the spacing around and between its words; what is inside quotes
    (so also a function's body) counts as it is."""
    out, key, text = [], [], []
    for m in TOKEN.finditer(sql):
        tok = m.group(0)
        if tok == ";":
            if key:
                out.append((" ".join(key), "".join(text).strip() + ";"))
            key, text = [], []
            continue
        comment = tok.startswith("--") or (tok.startswith("/*") and tok.endswith("*/"))
        if comment or tok.isspace():
            if key:
                text.append(tok)
            continue
        key.append(tok)
        text.append(tok)
    if key:
        raise SystemExit("unfinished statement: " + " ".join(key)[:200])
    return out


def new_files():
    src = (ROOT / "src/lib.rs").read_text()
    src = re.sub(r"^\s*//.*$", "", src, flags=re.M)
    items = re.findall(r'extension_sql_file!\(\s*"\.\./(sql/[^"]+)"(.*?)\);', src, re.S)
    left = []
    for path, rest in items:
        name = re.search(r'name = "(\w+)"', rest)
        needs = re.search(r'requires = \["(\w+)"\]', rest)
        left.append((path, name.group(1) if name else pathlib.Path(path).stem, needs and needs.group(1), "finalize" in rest))
    done, order = {None}, []
    while left:
        ready = [x for x in left if x[2] in done]
        ready = [x for x in ready if not x[3]] or ready
        if not ready:
            raise SystemExit("src/lib.rs: cannot order " + str(left))
        path, name, _, _ = ready[0]
        order.append(path)
        done.add(name)
        left.remove(ready[0])
    return order


def main():
    version = re.search(r"default_version = '([^']+)'", (ROOT / "allgres.control").read_text()).group(1)
    edge = f"{RELEASED}--{version}"
    released = gzip.decompress((ROOT / f"tests/upgrade/allgres--{RELEASED}.sql.gz").read_bytes()).decode()
    had = {key for key, _ in statements(released)}
    by_hand = lambda part: (ROOT / f"sql/upgrade/{edge}.{part}.sql").read_text().strip()

    out = [
        f"-- Allgres {RELEASED} to {version}. Written by scripts/make_upgrade_sql.py; do not edit.",
        f'\\echo Use "ALTER EXTENSION allgres UPDATE" to load this file. \\quit',
        by_hand("before"),
    ]
    for path in new_files():
        found = statements((ROOT / path).read_text())
        needed = [
            key not in had or bool(re.match(r"(GRANT|REVOKE|ALTER DEFAULT PRIVILEGES)\b", key))
            or (path.endswith(("grants_and_facade.sql", "backup.sql")) and key.startswith("DO "))
            for key, _ in found
        ]
        # DROP ... IF EXISTS goes with what it makes room for.
        for i, (key, _) in enumerate(found[:-1]):
            needed[i] |= needed[i + 1] and bool(re.search(r"\bDROP \w+ IF EXISTS\b", key))
        changed = [text for need, (_, text) in zip(needed, found) if need]
        if changed:
            out.append(f"-- {path}\n" + "\n\n".join(changed))
    out.append(by_hand("after"))
    text = "\n\n".join(out) + "\n"

    target = ROOT / f"sql/allgres--{edge}.sql"
    if "--check" in sys.argv:
        if not target.exists() or target.read_text() != text:
            raise SystemExit(f"{target.relative_to(ROOT)} is out of date: run scripts/make_upgrade_sql.py")
        return
    target.write_text(text)
    print(f"{target.relative_to(ROOT)}: {len(text)} bytes")


main()
