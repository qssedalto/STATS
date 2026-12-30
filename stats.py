#!/usr/bin/env python3
"""Read KeyCat statistics and publish independently readable SQLite day archives."""
import argparse
from contextlib import closing
from datetime import date, datetime, time, timedelta
import fcntl
import json
import os
from pathlib import Path
import shutil
import sqlite3
import sys
import tempfile
from zoneinfo import ZoneInfo

VOLUME = Path("/Volumes/Macintosh SSD")
DEFAULT_ROOT = VOLUME / "Projects.localized/Backup.localized/KeyCat"
ARCHIVE = "Statistics Daily"
LIVE_ROOT = Path.home() / "Library/Application Support/KeyCat Stats"
ZONE = ZoneInfo("Asia/Shanghai")
TABLES = {
    "input_counts": ("bucket_ms", "category", "name", "source"),
    "input_events": ("time_ms", "category", "name", "source", "origin"),
}
SCHEMA = """
CREATE TABLE input_counts (
    bucket_ms INTEGER NOT NULL, category TEXT NOT NULL, name TEXT NOT NULL,
    source TEXT NOT NULL, count INTEGER NOT NULL CHECK(count > 0),
    PRIMARY KEY(bucket_ms, category, name, source)
) WITHOUT ROWID;
CREATE TABLE input_events (
    time_ms INTEGER NOT NULL, category TEXT NOT NULL, name TEXT NOT NULL,
    source TEXT NOT NULL, origin TEXT NOT NULL, count INTEGER NOT NULL CHECK(count > 0),
    PRIMARY KEY(time_ms, category, name, source, origin)
) WITHOUT ROWID;
CREATE VIEW statistics_records AS
    SELECT bucket_ms AS time_ms, category, name, source, count,
           60000 AS precision_ms, 'legacy' AS origin FROM input_counts
    UNION ALL
    SELECT time_ms, category, name, source, count,
           CASE WHEN category GLOB 'char_daily_*' THEN 86400000
                WHEN category GLOB 'physical_distance_*' OR category GLOB 'raw_distance_*' THEN 1000
                ELSE 1 END AS precision_ms, origin FROM input_events;
CREATE TABLE cat_daily_rewards (
    day TEXT PRIMARY KEY, key_count INTEGER NOT NULL,
    fish_count INTEGER GENERATED ALWAYS AS (key_count / 300) STORED,
    observed_ms INTEGER NOT NULL
) WITHOUT ROWID;
CREATE TABLE category_summary (
    category TEXT PRIMARY KEY, records INTEGER NOT NULL, total INTEGER NOT NULL
) WITHOUT ROWID;
CREATE TABLE snapshot_info (key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;
PRAGMA user_version=3;
"""


def open_read(path):
    db = sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True, timeout=15)
    db.execute("PRAGMA query_only=ON")
    return db


def live_paths(day=None):
    candidates = [LIVE_ROOT / "StatsStatistics.sqlite"]
    daily = LIVE_ROOT / "StatsStatistics.daily"
    candidates.extend(daily.glob("????-??-??.sqlite") if day is None else [daily / f"{day}.sqlite"])
    return sorted({p.resolve() for p in candidates if p.is_file()})


def source_paths(root):
    supports = [
        Path.home() / "Library/Application Support",
        VOLUME / "Library/Application Support",
    ]
    candidates = set(live_paths())
    for base in supports:
        for app in ("KeyCat", "DeskCat"):
            folder = base / app
            candidates.add(folder / f"{app}Statistics.sqlite")
            candidates.update((folder / f"{app}Statistics.daily").glob("*.sqlite"))
    for app in ("KeyCat", "DeskCat"):
        candidates.update((root / f"{app} Backups").glob(f"*/{app}Backup.sqlite"))
    return sorted({p.resolve() for p in candidates if p.is_file()})


def signature(path):
    info = path.stat()
    wal = path.with_name(path.name + "-wal")
    try:
        journal = wal.stat()
        journal_signature = [journal.st_size, journal.st_mtime_ns] if journal.st_size else None
    except FileNotFoundError:
        journal_signature = None
    return [info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, journal_signature]


def fingerprint(paths):
    return {str(path): signature(path) for path in paths}


def day_string(milliseconds):
    return datetime.fromtimestamp(milliseconds // 1000, ZONE).date()


def bounds(day):
    return tuple(
        int(datetime.combine(d, time(), ZONE).timestamp()) * 1000
        for d in (day, day + timedelta(days=1))
    )


def table_columns(db, table):
    return {row[1] for row in db.execute(f"PRAGMA table_info({table})")}


def inspect_source(path):
    days = set()
    with closing(open_read(path)) as db:
        for table, keys in TABLES.items():
            columns = table_columns(db, table)
            if not columns:
                continue
            required = set(keys) - {"origin"} | {"count"}
            if not required <= columns:
                raise ValueError(f"统计表结构不兼容：{path} / {table}")
            timestamp = keys[0]
            first = db.execute(f"SELECT MIN({timestamp}) FROM {table}").fetchone()[0]
            last = db.execute(f"SELECT MAX({timestamp}) FROM {table}").fetchone()[0]
            if first is not None:
                day, end = day_string(first), day_string(last)
                while day <= end:
                    days.add(day)
                    day += timedelta(days=1)
        if table_columns(db, "cat_daily_rewards"):
            days.update(date.fromisoformat(day) for (day,) in db.execute("SELECT day FROM cat_daily_rewards"))
    return days


def copy_source(db, path, day):
    db.execute("ATTACH DATABASE ? AS source_db", (path.as_uri() + "?mode=ro",))
    try:
        with db:
            for table, keys in TABLES.items():
                columns = {r[1] for r in db.execute(f"PRAGMA source_db.table_info({table})")}
                if not columns:
                    continue
                timestamp = keys[0]
                primary = ", ".join(keys)
                selected = primary
                if table == "input_events" and "origin" not in columns:
                    selected = ", ".join(keys[:-1]) + ", 'legacy'"
                db.execute(f"""
                    INSERT INTO {table}({primary}, count)
                    SELECT {selected}, count FROM source_db.{table}
                    WHERE {timestamp} >= ? AND {timestamp} < ?
                    ON CONFLICT({primary}) DO UPDATE SET count=excluded.count
                    WHERE excluded.count > {table}.count
                """, bounds(day))
            if list(db.execute("PRAGMA source_db.table_info(cat_daily_rewards)")):
                db.execute("""
                    INSERT INTO cat_daily_rewards(day, key_count, observed_ms)
                    SELECT day, key_count, observed_ms FROM source_db.cat_daily_rewards WHERE day=?
                    ON CONFLICT(day) DO UPDATE SET
                        key_count=MAX(cat_daily_rewards.key_count, excluded.key_count),
                        observed_ms=MAX(cat_daily_rewards.observed_ms, excluded.observed_ms)
                """, (day.isoformat(),))
    finally:
        db.execute("DETACH DATABASE source_db")


def snapshot_info(path):
    if not path.exists():
        return {}
    with closing(open_read(path)) as db:
        return dict(db.execute("SELECT key,value FROM snapshot_info"))


def publish_day(target, day, sources):
    before = fingerprint(sources)
    previous = snapshot_info(target)
    if previous.get("sources") == json.dumps(before, sort_keys=True):
        return False
    fd, name = tempfile.mkstemp(prefix=f".{day}-", suffix=".tmp", dir=target.parent)
    os.close(fd)
    temporary = Path(name)
    try:
        if target.exists():
            shutil.copyfile(target, temporary)
        with closing(sqlite3.connect(temporary.as_uri() + "?mode=rw", uri=True, timeout=15)) as db:
            db.execute("PRAGMA synchronous=FULL")
            if not target.exists():
                db.executescript(SCHEMA)
            for source in sources:
                copy_source(db, source, day)
            if fingerprint(sources) != before:
                raise RuntimeError(f"{day}：统计来源在备份期间发生变化，下次重试")
            with db:
                db.execute("DELETE FROM category_summary")
                db.execute("""
                    INSERT INTO category_summary
                    SELECT category, COUNT(*), SUM(count) FROM statistics_records GROUP BY category
                """)
                rows = db.execute("SELECT EXISTS(SELECT 1 FROM category_summary) OR EXISTS(SELECT 1 FROM cat_daily_rewards)").fetchone()[0]
                if not rows:
                    return False
                db.executemany("INSERT OR REPLACE INTO snapshot_info VALUES (?,?)", [
                    ("date", day.isoformat()),
                    ("timezone", ZONE.key),
                    ("saved_at", datetime.now(ZONE).isoformat(timespec="seconds")),
                    ("sources", json.dumps(before, sort_keys=True)),
                ])
            if db.execute("PRAGMA quick_check(1)").fetchone() != ("ok",):
                raise RuntimeError(f"{day}：备份完整性检查失败")
        with temporary.open("rb") as handle:
            os.fsync(handle.fileno())
        os.replace(temporary, target)
        return True
    finally:
        temporary.unlink(missing_ok=True)


def backup(root, explicit_sources, completed_only):
    target = root / ARCHIVE
    if not root.is_dir():
        raise FileNotFoundError(f"备份根目录不可用：{root}")
    target.mkdir(mode=0o700, exist_ok=True)
    with (target / ".backup.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RuntimeError("另一个备份任务正在运行")
        paths = sorted({p.resolve(strict=True) for p in explicit_sources}) if explicit_sources else source_paths(root)
        if not paths:
            raise FileNotFoundError("找不到 STATS、KeyCat 或 DeskCat 统计数据库")
        sources_by_day = {}
        for source in paths:
            for day in inspect_source(source):
                sources_by_day.setdefault(day, []).append(source)
        today = datetime.now(ZONE).date()
        updated, errors = [], []
        for day, paths in sorted(sources_by_day.items()):
            if completed_only and day >= today:
                continue
            try:
                if publish_day(target / f"{day}.sqlite", day, paths):
                    updated.append(day.isoformat())
                    print(f"{day} 已备份", file=sys.stderr, flush=True)
            except (OSError, ValueError, sqlite3.Error, RuntimeError) as error:
                errors.append(str(error))
        print(json.dumps({"days": len(list(target.glob("????-??-??.sqlite"))),
                          "updated": updated, "errors": errors}, ensure_ascii=False))
        return bool(errors)


def list_days(root):
    folder = root / ARCHIVE
    return [
        {"day": p.stem, "bytes": p.stat().st_size}
        for p in sorted(folder.glob("????-??-??.sqlite"), reverse=True)
    ]


def open_day(root, day, live):
    if not live:
        return open_read(root / ARCHIVE / f"{day}.sqlite")
    # The writer partitions in Asia/Shanghai; copy only the selected day.
    # Merge by original primary key, never modifying the live files.
    db = sqlite3.connect(":memory:", uri=True, timeout=15)
    try:
        db.executescript(SCHEMA)
        for path in live_paths(day):
            copy_source(db, path, day)
        db.execute("INSERT INTO category_summary SELECT category,COUNT(*),SUM(count) FROM statistics_records GROUP BY category")
        db.execute("INSERT INTO snapshot_info VALUES ('saved_at',?)", (datetime.now(ZONE).isoformat(timespec="seconds"),))
        db.commit()
        db.execute("PRAGMA query_only=ON")
        return db
    except BaseException:
        db.close()
        raise


def live_days():
    daily = LIVE_ROOT / "StatsStatistics.daily"
    days = {}
    for path in daily.glob("????-??-??.sqlite"):
        try:
            day = date.fromisoformat(path.stem).isoformat()
            days[day] = path.stat().st_size
        except (OSError, ValueError):
            continue
    days.setdefault(datetime.now(ZONE).date().isoformat(), 0)
    return [{"day": day, "bytes": size} for day, size in sorted(days.items(), reverse=True)]


def summarize(root, day, live=False):
    with closing(open_day(root, day, live)) as db:
        return {
            "categories": [
                {"category": category, "records": records, "total": total}
                for category, records, total in db.execute(
                    "SELECT category,records,total FROM category_summary ORDER BY total DESC,category"
                )
            ],
            "saved_at": db.execute("SELECT value FROM snapshot_info WHERE key='saved_at'").fetchone()[0],
        }


def recent_records(root, day, category, live=False):
    with closing(open_day(root, day, live)) as db:
        recent = [
            dict(zip(("time_ms", "name", "source", "count", "precision_ms"), row))
            for row in db.execute("""
                SELECT time_ms,name,source,count,precision_ms
                FROM statistics_records WHERE category=?
                ORDER BY time_ms DESC, name, source LIMIT 100
            """, (category,))
        ]
        ranking = [
            dict(zip(("name", "source", "records", "total"), row))
            for row in db.execute("""
                SELECT name,source,COUNT(*),SUM(count)
                FROM statistics_records WHERE category=?
                GROUP BY name,source ORDER BY SUM(count) DESC,name,source
            """, (category,))
        ]
        return {"recent": recent, "ranking": ranking}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", default=DEFAULT_ROOT, type=Path)
    parser.add_argument("--live", action="store_true", help="query standalone local data without an external archive")
    commands = parser.add_subparsers(dest="command", required=True)
    backup_command = commands.add_parser("backup")
    backup_command.add_argument("--source", action="append", type=Path, default=[])
    backup_command.add_argument("--completed-only", action="store_true")
    commands.add_parser("days")
    summary_command = commands.add_parser("summary")
    summary_command.add_argument("day", type=date.fromisoformat)
    records_command = commands.add_parser("records")
    records_command.add_argument("day", type=date.fromisoformat)
    records_command.add_argument("category")
    args = parser.parse_args()
    try:
        if args.command == "backup":
            return backup(args.root, args.source, args.completed_only)
        if args.command == "days":
            result = live_days() if args.live else list_days(args.root)
        elif args.command == "summary":
            result = summarize(args.root, args.day, args.live)
        else:
            result = recent_records(args.root, args.day, args.category, args.live)
        print(json.dumps(result, ensure_ascii=False))
        return 0
    except (OSError, ValueError, sqlite3.Error, RuntimeError) as error:
        print(str(error), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
