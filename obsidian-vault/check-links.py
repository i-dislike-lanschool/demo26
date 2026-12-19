#!/usr/bin/env python3
"""Проверка вики-ссылок Obsidian в хранилище.

Проходит по всем .md файлам, находит [[ссылки]] (включая ![[вложения]],
алиасы после | и якоря после #) и проверяет, что цель существует.

Запуск:  python3 obsidian-vault/check-links.py
Выход:   0 — все ссылки валидны, 1 — есть битые.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

VAULT = Path(__file__).resolve().parent
LINK_RE = re.compile(r"(!?)\[\[([^\]]+?)\]\]")
NON_NOTE_SUFFIXES = {".png", ".jpg", ".jpeg", ".gif", ".webp", ".pdf",
                     ".canvas", ".mp3", ".m4a", ".wav", ".mp4", ".svg"}


def iter_notes() -> list[Path]:
    return sorted(p for p in VAULT.rglob("*.md") if ".obsidian" not in p.parts)


def strip_code(text: str) -> str:
    """Убираем содержимое блоков кода, чтобы не ловить примеры ссылок."""
    text = re.sub(r"```.*?```", "", text, flags=re.S)
    return re.sub(r"`[^`\n]*`", "", text)


def build_index() -> tuple[set[str], set[str]]:
    """Имена заметок (без .md) и имена вложений (с расширением)."""
    notes, files = set(), set()
    for path in VAULT.rglob("*"):
        if not path.is_file() or ".obsidian" in path.parts:
            continue
        if path.suffix == ".md":
            notes.add(path.stem)
        elif path.suffix.lower() in NON_NOTE_SUFFIXES:
            files.add(path.name)
    return notes, files


def main() -> int:
    notes, files = build_index()
    known = notes | files
    broken: list[tuple[str, int, str]] = []
    total = 0

    for path in iter_notes():
        rel = path.relative_to(VAULT)
        text = strip_code(path.read_text(encoding="utf-8"))
        for lineno, line in enumerate(text.splitlines(), start=1):
            for embed, target in LINK_RE.findall(line):
                total += 1
                name = target.split("|", 1)[0].split("#", 1)[0].strip()
                if not name:  # [[#Заголовок]] — ссылка внутри заметки
                    continue
                name = name.replace("\\", "/").split("/")[-1]
                candidates = {name, name + ".md"} if not embed else {name}
                if candidates & known:
                    continue
                if not embed and name in notes:
                    continue
                broken.append((str(rel), lineno, target))

    print(f"Заметок: {len(notes)} · уникальных целей: {len(known)} · ссылок: {total}")
    if not broken:
        print("Все вики-ссылки валидны.")
        return 0

    print(f"Битые ссылки: {len(broken)}")
    for rel, lineno, target in broken:
        print(f"  {rel}:{lineno} → [[{target}]]")
    return 1


if __name__ == "__main__":
    sys.exit(main())
