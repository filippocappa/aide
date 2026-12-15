"""Nightly backup of data/ to ~/aide-backups. Run by deploy/aide-backup.timer; restore notes in README.md.

Each backup is one folder named by its local date. Databases are copied with SQLite's online backup
(safe while the service is writing) and checked with integrity_check. The Gmail refresh token lives
in .env, not the database, so its lines are copied too, readable by the owner only.

Photos (data/photos) never change once saved, so they go to one shared folder, ~/aide-backups/photos,
and each night copies only the new ones. Study files (data/files, PDFs) go the same way to ~/aide-backups/files
(a Moodle file changed there keeps its name, so the backup keeps the first version; Moodle has the rest).
Pruning dated folders leaves both alone. Lecture recordings (data/audio) aren't backed up: they're large, and
their transcripts are in the database. Nor are videos' shorts (data/shorts, MP4s): `python -m aide.shorts` makes
one again. Nor is GTT's timetable (data/gtt.db, 85 MB): it's rebuilt from GTT every night.

The Obsidian vault (AIDE_VAULT_DIR, data/obsidian) goes into each dated folder as obsidian/, text only: notes,
cards with their review data, and anything else the user keeps there (Verbatim's meeting notes in Meetings/).
Its PDFs, images and videos are left out: Aide writes them again from data/files and the study store, and with
them each copy would be ~450 MB.
"""

import logging
import os
import re
import shutil
import sqlite3
import sys
from datetime import date, datetime
from pathlib import Path
from zoneinfo import ZoneInfo

from dotenv import dotenv_values

log = logging.getLogger("aide.backup")

KEEP_DAILY = 14
KEEP_WEEKLY = 8
DATED = re.compile(r"^\d{4}-\d{2}-\d{2}$")
SKIP_SUFFIXES = ("-wal", "-shm", "-journal")  # folded into the copy by the backup API
SKIP_NAMES = ("gtt.db", "gtt.db.tmp")  # rebuilt from GTT's feed


class BackupError(RuntimeError):
    pass


def copy_database(src: Path, dst: Path) -> None:
    """Online backup of one SQLite file, then integrity_check on the copy."""
    source = sqlite3.connect(src)  # read-write open: a read-only one can fail on a WAL file with no -shm
    target = sqlite3.connect(dst)
    try:
        source.backup(target)
        target.execute("PRAGMA journal_mode=DELETE")  # one self-contained file, no -wal next to it
    finally:
        target.close()
        source.close()
    check = sqlite3.connect(f"file:{dst}?mode=ro", uri=True)
    try:
        result = [r[0] for r in check.execute("PRAGMA integrity_check")]
    finally:
        check.close()
    if result != ["ok"]:
        raise BackupError(f"integrity_check failed on the copy of {src.name}: {'; '.join(result[:5])}")


def gmail_lines(env_file: Path) -> str:
    values = dotenv_values(env_file) if env_file.exists() else {}
    return "".join(f"{k}={v}\n" for k, v in values.items() if k.startswith("GMAIL_") and v)


def mirror_photos(src: Path, dst: Path) -> int:
    """Copy the photos `dst` doesn't have yet. Returns how many were copied."""
    if not src.is_dir():
        return 0
    dst.mkdir(mode=0o700, exist_ok=True)
    copied = 0
    for path in src.iterdir():
        if path.is_file() and not path.name.startswith(".") and not (dst / path.name).exists():
            tmp = dst / f".{path.name}.tmp"
            shutil.copy2(path, tmp)
            tmp.rename(dst / path.name)
            copied += 1
    return copied


VAULT_SKIP = ("*.pdf", "*.jpg", "*.jpeg", "*.png", "*.gif", "*.webp", "*.mp4", "*.mov", ".*")


def backup(data_dir: Path, dest_root: Path, env_file: Path, day: date, vault_dir: Path | None = None) -> Path:
    """Write one backup folder for `day`, replacing an earlier one from the same day."""
    if not data_dir.is_dir():
        raise BackupError(f"no data folder at {data_dir}")
    dest_root.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(dest_root, 0o700)
    final = dest_root / day.isoformat()
    tmp = dest_root / f".{day.isoformat()}.tmp"
    shutil.rmtree(tmp, ignore_errors=True)
    tmp.mkdir(mode=0o700)
    try:
        for path in sorted(data_dir.iterdir()):
            if not path.is_file() or path.name.endswith(SKIP_SUFFIXES) or path.name in SKIP_NAMES:
                continue
            if path.suffix in (".db", ".sqlite", ".sqlite3"):
                copy_database(path, tmp / path.name)
            else:
                shutil.copy2(path, tmp / path.name)
        if token := gmail_lines(env_file):
            fd = os.open(tmp / "gmail.env", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "w") as f:
                f.write(token)
        if vault_dir is not None and vault_dir.is_dir():
            shutil.copytree(vault_dir, tmp / "obsidian", ignore=shutil.ignore_patterns(*VAULT_SKIP))
    except BaseException:
        shutil.rmtree(tmp, ignore_errors=True)
        raise
    # Swap in only a complete, checked backup.
    shutil.rmtree(final, ignore_errors=True)
    tmp.rename(final)
    mirror_photos(data_dir / "photos", dest_root / "photos")
    mirror_photos(data_dir / "files", dest_root / "files")
    return final


def to_keep(days: list[date], daily: int = KEEP_DAILY, weekly: int = KEEP_WEEKLY) -> set[date]:
    """The newest `daily` backups, plus the newest backup of each of the newest `weekly` ISO weeks."""
    newest_first = sorted(days, reverse=True)
    keep = set(newest_first[:daily])
    weeks: dict[tuple[int, int], date] = {}
    for d in newest_first:
        weeks.setdefault(d.isocalendar()[:2], d)
    keep |= set(list(weeks.values())[:weekly])
    return keep


def prune(dest_root: Path) -> list[Path]:
    folders = {date.fromisoformat(p.name): p for p in dest_root.iterdir() if p.is_dir() and DATED.match(p.name)}
    keep = to_keep(list(folders))
    removed = [p for d, p in sorted(folders.items()) if d not in keep]
    for p in removed:
        shutil.rmtree(p)
    return removed


def main() -> None:
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(name)s: %(message)s")
    env_file = Path(".env").resolve()
    for key, value in dotenv_values(env_file).items() if env_file.exists() else ():
        os.environ.setdefault(key, value or "")
    data_dir = Path(os.environ.get("AIDE_DB_PATH") or "./data/aide.db").resolve().parent
    dest_root = Path(os.environ.get("AIDE_BACKUP_DIR") or "~/aide-backups").expanduser()
    vault_dir = Path(os.environ.get("AIDE_VAULT_DIR") or "./data/obsidian").resolve()
    try:
        folder = backup(data_dir, dest_root, env_file, datetime.now(ZoneInfo(os.environ.get("AIDE_TIMEZONE") or "UTC")).date(),
                        vault_dir)
        removed = prune(dest_root)
    except Exception as e:
        log.error("backup FAILED: %s", e, exc_info=not isinstance(e, BackupError))
        sys.exit(1)
    files = ", ".join(f"{p.name} {p.stat().st_size / 1024:.0f} kB" for p in sorted(folder.iterdir()))
    kept = sum(1 for p in dest_root.iterdir() if p.is_dir() and DATED.match(p.name))
    log.info("backup ok: %s (%s); integrity_check ok; %d kept, %d pruned", folder, files, kept, len(removed))


if __name__ == "__main__":
    main()
