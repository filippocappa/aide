from datetime import timedelta

from aide.db import Database


def test_wal_mode_on_disk(tmp_path):
    db = Database(tmp_path / "sub" / "aide.db")
    assert db.conn.execute("PRAGMA journal_mode").fetchone()[0] == "wal"
    db.close()


def test_idle_conversation_rolls_over():
    db = Database(":memory:")
    first = db.current_conversation("discord", timedelta(hours=6))
    assert db.current_conversation("discord", timedelta(hours=6)) == first
    assert db.current_conversation("discord", timedelta(0)) != first


def test_migrates_pre_think_database(tmp_path):
    import sqlite3
    path = tmp_path / "old.db"
    old = sqlite3.connect(path)
    old.execute("CREATE TABLE conversations (id INTEGER PRIMARY KEY, channel TEXT NOT NULL, "
                "started_at TEXT NOT NULL, last_active_at TEXT NOT NULL)")
    old.close()
    db = Database(path)
    conv = db.new_conversation("discord")
    db.set_conversation_model(conv, "smart")
    assert db.conversation_model(conv) == "smart"


def test_the_audit_log_is_kept_ninety_days():
    from datetime import timedelta

    from aide.db import AUDIT_KEPT, Database, utcnow
    db = Database(":memory:")
    for days in (-1, 1):
        db.conn.execute("INSERT INTO audit_log (ts, tool, args, result) VALUES (?, 'x', '{}', '')",
                        ((utcnow() - AUDIT_KEPT + timedelta(days=days)).isoformat(),))
    db.audit("y", {}, "ok")
    assert [r[0] for r in db.conn.execute("SELECT tool FROM audit_log ORDER BY id")] == ["x", "y"]
