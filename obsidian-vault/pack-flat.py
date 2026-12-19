#!/usr/bin/env python3
"""Сборка плоского ZIP из хранилища.

Все заметки кладутся в корень архива — без папок, без .obsidian, без README,
чтобы архив распаковывался прямо в существующий vault и не перезаписывал
его настройки и собственную документацию.

Вики-ссылки Obsidian разрешаются по имени файла, поэтому после распаковки
[[План адаптации]] по-прежнему ведёт на «План адаптации.md», хотя папок больше нет.

Запуск:  python3 obsidian-vault/pack-flat.py
Результат: systemmatica-vault-flat.zip в корне репозитория
"""

from __future__ import annotations

import re
import sys
import zipfile
from pathlib import Path

VAULT = Path(__file__).resolve().parent
OUT = VAULT.parent / "systemmatica-vault-flat.zip"
SKIP = {"README.md"}              # своя документация хранилища, не для чужого vault
SKIP_DIRS = {".obsidian"}


def notes() -> list[Path]:
    return sorted(
        p for p in VAULT.rglob("*.md")
        if not (set(p.relative_to(VAULT).parts) & SKIP_DIRS)
        and p.relative_to(VAULT).as_posix() not in SKIP
    )


def flatten(text: str) -> str:
    """Убираем ссылки на файлы, которых нет в плоском архиве (README)."""
    return re.sub(r"^.*\[\[README\]\].*$\n?", "", text, flags=re.M)


def main() -> int:
    files = notes()
    names = [p.name for p in files]
    dupes = {n for n in names if names.count(n) > 1}
    if dupes:
        print("Одинаковые имена файлов — Obsidian не сможет их различить:", dupes)
        return 1

    with zipfile.ZipFile(OUT, "w", zipfile.ZIP_DEFLATED) as zf:
        for path in files:
            zf.writestr(path.name, flatten(path.read_text(encoding="utf-8")))

    size = OUT.stat().st_size
    print(f"Готово: {OUT.name} — {len(files)} заметок, {size / 1024:.0f} КБ, всё в корне архива")
    return 0


if __name__ == "__main__":
    sys.exit(main())
