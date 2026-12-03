#!/usr/bin/env python3
"""LINIA2 (1027, п. 5.6): итог замеров скорости (uitest.yml, машина bgfg) и сравнение с порогами.

  python3 ci/perf-check.py <perf.log> ci/perf-baseline.json  → Markdown в stdout; код 1 — хуже порога.
Строки теста: «L2-PERF <ключ> <значение>» (Linia2PerfTests.swift); XCTest-метрики — строки «measured [...]» xcodebuild.
perf-baseline.json: {"<ключ>": {"base": <число>, "floor": <минимальный запас в тех же единицах>}, "_factor": 1.5}
Порог = max(base × factor, base + floor). Ключа нет в файле — только запись (без проверки).
Больше — хуже для всех ключей, кроме list_chats (число чатов, информационно).
"""
import json
import re
import sys

NAMES = {
    "launch_wall_ms": "Холодный запуск до первого экрана (часы теста), мс",
    "launch_ff_ms": "Холодный запуск: первый кадр (приложение, от старта процесса), мс",
    "launch_ui_ms": "Интерфейс готов (приложение), мс",
    "chatlist_ms": "Список чатов отрисован (приложение), мс",
    "list_chats": "Чатов в списке",
    "list_swipe_ms": "Список 100 чатов: одно быстрое смахивание до покоя (часы теста), мс",
    "list_hitch_mss": "Список: hitch (приложение), мс/с",
    "list_scroll_s": "Список: время прокрутки в замере, с",
    "chat_open_first_wall_ms": "Длинный чат: первое открытие (с сервера, часы теста), мс",
    "chat_open_wall_ms": "Длинный чат: открытие из кэша (часы теста), мс",
    "chat_open_ms": "Открыл чат → сообщения видны (приложение), мс",
    "feed_older_swipe_ms": "Лента: смахивание к старым с догрузкой (часы теста), мс",
    "feed_swipe_ms": "Лента 300 сообщений: одно быстрое смахивание до покоя (часы теста), мс",
    "feed_hitch_mss": "Лента: hitch (приложение), мс/с",
    "feed_scroll_s": "Лента: время прокрутки в замере, с",
    "mem_peak_mb": "Пик памяти (приложение), МБ",
}
INFO = {"list_chats", "list_scroll_s", "feed_scroll_s"}


def main():
    log = open(sys.argv[1], encoding="utf-8", errors="replace").read()
    try:
        base = json.load(open(sys.argv[2], encoding="utf-8"))
    except Exception:  # noqa
        base = {}
    factor = float(base.get("_factor", 1.5))
    vals = {}
    for m in re.finditer(r"L2-PERF (\S+) (-?[\d.]+)", log):
        vals[m.group(1)] = float(m.group(2))
    measured = re.findall(r"Test Case '-\[\S+ (\S+)\]' measured \[([^\]]+)\] average: ([\d.]+), relative standard deviation: ([\d.]+%)", log)
    bad = []
    print("### Скорость и плавность (iPhone SE)\n")
    if not vals:
        print("Замеров нет (тест не дошёл до них) ❌")
        return 1
    print("| Замер | Значение | База | Порог | |\n|---|---:|---:|---:|---|")
    for k in list(NAMES) + sorted(set(vals) - set(NAMES)):
        if k not in vals:
            continue
        v = vals[k]
        b = base.get(k) if isinstance(base.get(k), dict) else None
        if b and k not in INFO and v >= 0:
            lim = max(b["base"] * factor, b["base"] + float(b.get("floor", 0)))
            ok = v <= lim
            if not ok:
                bad.append(k)
            print("| %s | **%.1f** | %.1f | %.1f | %s |" % (NAMES.get(k, k), v, b["base"], lim, "✅" if ok else "❌ хуже порога"))
        else:
            print("| %s | **%.1f** | — | — | запись |" % (NAMES.get(k, k), v))
    if measured:
        print("\n<details><summary>XCTest measure(metrics:) — среднее, разброс</summary>\n\n| Тест | Метрика | Среднее | RSD |\n|---|---|---:|---:|")
        for t, metric, avg, rsd in measured:
            print("| %s | %s | %s | %s |" % (t, metric, avg, rsd))
        print("\n</details>")
    print("\nПорог = max(база × %.1f, база + запас); база — ci/perf-baseline.json." % factor)
    if bad:
        print("\n**Хуже порога: %s** ❌ — сборка не уходит в TestFlight." % ", ".join(bad))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
