#!/usr/bin/env python3
"""Writes the hand-written inputs of the "sock" target (fuzz/corpus/sock), whose format is binary: see t_sock in
harness.c. Run it after changing that format or to add a scenario; then fuzz/run.sh replay. The inputs of the other
targets are plain text, and the found-* files come from fuzz/run.sh keep."""
import os

ROOT, APP, STRANGER = 0, 1, 2
def connect(kind, started_by=0): return bytes([((3 + 4 * started_by if kind == 3 else kind) << 3)])
def image(started_by): return connect(3, started_by)       # Fan Monitor as started by that stranger's exec
def send(who, text): return bytes([(who << 3) | 1, len(text)]) + text.encode()
def run(ms=40): return bytes([(ms // 40 << 3) | 2])         # one pass of the daemon
def later(ms): return bytes([(ms // 250 << 3) | 3])
def eof(who): return bytes([(who << 3) | 4])
def reads(who, clients, n=4):                               # the client takes n*n*8 more bytes of reply
    while n % clients != who: n += 1
    return bytes([(n << 3) | 5])
def gone(who): return bytes([(who << 3) | 6])
def more(sub, x=None, high=0): return bytes([((sub + 8 * high) << 3) | 7]) + (b"" if x is None else bytes([x]))
def eintr(nth=1): return more(0, high=nth - 1)             # a signal at the daemon's nth next read or write
def at_most(who, n): return more(1, who + 8 * n)            # its bytes arrive at most n per read
def answer(who): return more(2, who)
def answer_of(who, other): return more(3, who + 8 * other)  # the answer to another client's challenge
def execs(who): return more(4, who)
def logs(who): return more(5, who)
CHECK = more(6)                                             # the signature worker does one check
EXPIRE = more(7)                                            # 301 s go by
ANSWERS, HANGS = bytes([0x12]), bytes([0x0a])              # the last step: a pass; then the worker answers, or hangs
def state(bits): return bytes([0x12 | bits << 5])           # the same, with the daemon in a state that refuses (fz_reset)
NO_HIGH = bytes([0x12 | 8])                                 # ANSWERS on a Mac without High Power (bit 3: lowpowermode only)

# A new connection takes one pass to be accepted and one to be read: after ask() its challenge has left.
def ask(who, clients, line): return reads(who, clients) + send(who, line) + run() * 2
# Fan Monitor's own exchange: command, challenge, answer, check of the signature, reply.
def exchange(who, clients, line): return ask(who, clients, line) + answer(who) + run() + CHECK + run()

SEEDS = {
    # before the challenge existed (5 Dec): the app ones now answer it
    "app-purge-power": connect(APP) + exchange(0, 1, "purge-power-history\n"),
    "app-lid-renew": connect(APP) + exchange(0, 1, "lid-awake renew 90 1\n"),
    "app-dev-sleep": connect(APP) + exchange(0, 1, "dev sleep\n"),
    "app-dev-thresholds": connect(APP) + exchange(0, 1, "dev thresholds test\n"),
    "app-dev-sleep-refused": connect(APP) + exchange(0, 1, "dev sleep-refused on\n"),
    "stranger-purge-power": connect(STRANGER) + exchange(0, 1, "purge-power-history\n"),
    "root-auto": connect(ROOT) + send(0, "auto\n") + run() + run() + reads(0, 1) + run(),
    "stranger-auto": connect(STRANGER) + send(0, "auto\n") + run() + reads(0, 1) + run(),
    "app-manual-in-two": connect(APP) + reads(0, 1) + send(0, "manual 5") + run() * 2 + send(0, "0 0\n") + run() + answer(0) + run() + CHECK + run(),
    "data-after-reply": connect(APP) + exchange(0, 1, "auto\n") + send(0, "manual 0 0\n") + run(),
    "eintr": connect(ROOT) + send(0, "quiet 150\n") + eintr() + run() + run() + reads(0, 1) + eintr() + run() + run(),
    "flood-then-root": connect(STRANGER) * 20 + run(0) + connect(ROOT) + send(20, "profile battery aggressive\n") + later(750) * 6,
    "gone-before-reply": connect(APP) + ask(0, 1, "keep-awake off\n") + answer(0) + gone(0) + run() + CHECK + run(),
    "gone-mid-request": connect(APP) + send(0, "profile ac ") + run() + gone(0) + run(),
    "half-close": connect(ROOT) + send(0, "aut") + run() + eof(0) + run() + reads(0, 1) + run(),
    "never-reads": connect(APP) + send(0, "procs\n") + run() + run() + later(1500) + later(1500),
    "nine-silent": connect(STRANGER) * 9 + run() + later(1000) * 5,
    "short-reads": connect(ROOT) + at_most(0, 2) + send(0, "energy-mode all 1\n") + run(0) * 12 + reads(0, 1) + run(),
    "slow-reader": connect(STRANGER) + send(0, "procs\n") + run() + (reads(0, 1, 1) + run(0)) * 12,
    "three-kinds": connect(ROOT) + connect(APP) + connect(STRANGER) + reads(0, 3, 6) + reads(1, 3) + reads(2, 3, 5)
                   + send(0, "manual 100 60\n") + send(1, "auto\n") + send(2, "quiet off\n") + run() * 2 + answer(1) + answer(2) + run() + CHECK * 2 + run(),
    "timeout-then-line": connect(APP) + run() + later(2250) + send(0, "auto\n") + run() + reads(0, 1) + run(),
    "too-long-in-pieces": connect(STRANGER) + (send(0, "x" * 100) + run(0)) * 3 + reads(0, 1) + run(),
    # the challenge: Fan Monitor
    "app-auto": connect(APP) + exchange(0, 1, "auto\n"),
    "app-known-then-expired": connect(APP) + exchange(0, 1, "quiet 150\n") + connect(APP) + ask(1, 2, "quiet off\n") + answer(1) + run()
                              + EXPIRE + connect(APP) + exchange(2, 3, "manual 30 60\n"),
    "app-refused-states": connect(APP) + exchange(0, 1, "manual 40 60\n") + state(1),
    "app-answer-in-pieces": connect(APP) + at_most(0, 5) + ask(0, 1, "auto\n") + answer(0) + run(0) * 7 + CHECK + run(),
    "app-answer-late": connect(APP) + ask(0, 1, "auto\n") + later(1750) + answer(0) + run() + CHECK + run(),
    "app-command-late": connect(APP) + run() + later(1000) + ask(0, 1, "auto\n") + later(1250) + answer(0) + run() + CHECK + run(),  # the challenge does not renew the 2 s
    "app-answer-too-late": connect(APP) + ask(0, 1, "auto\n") + later(2250) + answer(0) + run() + CHECK + run(),
    "app-wrong-nonce": connect(APP) + ask(0, 1, "auto\n") + send(0, "response 0123456789abcdef\n") + run() + CHECK + run(),
    "app-answers-twice": connect(APP) + ask(0, 1, "auto\n") + answer(0) + answer_of(0, 0) + run() + CHECK + run(),
    "app-other-nonce": connect(APP) * 2 + reads(1, 2, 5) + send(1, "quiet 150\n") + ask(0, 2, "auto\n") + answer_of(1, 0) + answer(0) + run() + CHECK * 2 + run(),
    "app-junk-while-checked": connect(APP) + ask(0, 1, "quiet 150\n") + answer(0) + run() + send(0, "junk\n") + CHECK + run(),
    "app-eintr-after-answer": connect(APP) + ask(0, 1, "quiet 150\n") + answer(0) + eintr(2) + run() + CHECK + run(),
    "app-gone-while-checked": connect(APP) + ask(0, 1, "quiet 150\n") + answer(0) + run() + gone(0) + later(500) + CHECK + run(),
    "app-half-close-after-answer": connect(APP) + ask(0, 1, "quiet 150\n") + answer(0) + eof(0) + run() + CHECK + run(),
    "check-hangs": connect(APP) + ask(0, 1, "quiet 150\n") + answer(0) + run() + later(1000) + later(1250) + connect(ROOT) + reads(1, 2, 5) + send(1, "manual 30 60\n") + run() + HANGS,
    "check-answers-late": connect(APP) + ask(0, 1, "manual 30 60\n") + answer(0) + run() + later(2250) + CHECK + run() + connect(APP) + exchange(1, 2, "quiet 150\n"),
    "challenge-not-read": connect(APP) + send(0, "auto\n") + run() * 2 + later(1000) + later(1250) + run(),
    "challenge-read-slowly": connect(APP) + send(0, "quiet 150\n") + run() * 2 + (reads(0, 1, 1) + run(0)) * 4 + answer(0) + run() + CHECK + reads(0, 1) + run(),
    "eight-challenged-then-app": connect(STRANGER) * 8 + connect(APP) + b"".join(reads(i, 9, 9) + send(i, "auto\n") for i in range(8)) + run() * 2
                                 + reads(8, 9) + send(8, "quiet 150\n") + later(2250) + run() * 2 + answer(8) + run() + ANSWERS,
    "challenge-instead-of-response": connect(APP) + ask(0, 1, "auto\n") + send(0, "challenge 0123456789abcdef\n") + run() + CHECK + run(),
    "challenge-first": connect(APP) + ask(0, 1, "challenge 0123456789abcdef\n"),
    "app-previous-response": connect(APP) + exchange(0, 1, "auto\n") + connect(APP) + ask(1, 2, "auto\n") + answer_of(1, 0) + run() + CHECK + run(),
    "response-first": connect(APP) + ask(0, 1, "response 0123456789abcdef\n"),
    "app-second-command": connect(APP) + ask(0, 1, "auto\n") + send(0, "quiet 150\n") + run() + CHECK + run(),
    # (9 Dec 2026) a Mac without High Power: High Power refused with "no high power", Low Power queued, over the socket
    "app-energy-no-high-power": connect(APP) + exchange(0, 1, "energy-mode ac 2\n") + connect(ROOT) + ask(1, 2, "energy-mode all 2\n")
                                + connect(APP) + exchange(2, 3, "energy-mode battery 1\n") + NO_HIGH,
    "app-nine-checks": b"".join(connect(APP) + exchange(k, k + 1, "auto\n") + EXPIRE for k in range(9)),
    # the challenge: strangers. None of these may get "ok".
    "stranger-answers": connect(STRANGER) + exchange(0, 1, "auto\n"),
    "stranger-guesses-ahead": connect(STRANGER) + ask(0, 1, "auto\nresponse 0123456789abcdef\n") + CHECK + run(),
    "stranger-execs-after-answer": connect(STRANGER) + ask(0, 1, "manual 0 0\n") + answer(0) + execs(0) + run() + CHECK + run() + ANSWERS,
    "stranger-execs-before-read": connect(STRANGER) + reads(0, 1) + send(0, "manual 0 0\n") + execs(0) + run() * 2 + answer(0) + run() + CHECK + run() + ANSWERS,
    "stranger-execs-while-checked": connect(STRANGER) + ask(0, 1, "manual 0 0\n") + answer(0) + run() + execs(0) + CHECK + run() + ANSWERS,
    "stranger-execs-then-silent": connect(STRANGER) + reads(0, 1) + send(0, "manual 0 0\n") + execs(0) + run() * 2 + later(2250) + ANSWERS,
    "stranger-image-logs-after": connect(STRANGER) + reads(0, 1) + at_most(0, 13) + send(0, "manual 0 0\n") + execs(0) + run() * 2 + answer(0) + logs(0) + run() * 2 + CHECK + run() + ANSWERS,
    "stranger-image-logs-same-read": connect(STRANGER) + reads(0, 1) + send(0, "manual 0 0\n") + execs(0) + run() * 2 + answer(0) + logs(0) + run() + CHECK + run() + ANSWERS,
    "stranger-image-logs-eintr": connect(STRANGER) + reads(0, 1) + at_most(0, 13) + send(0, "manual 0 0\n") + execs(0) + run() * 2 + answer(0) + logs(0) + eintr(3) + run() * 2 + CHECK + run() + ANSWERS,
    "stranger-image-logs-before": connect(STRANGER) + reads(0, 1) + send(0, "manual 0 0\n") + execs(0) + run() * 2 + logs(0) + run() + answer(0) + run() + CHECK + run() + ANSWERS,
    "stranger-image-known": connect(STRANGER) + reads(0, 1) + send(0, "manual 0 0\n") + execs(0) + image(0) + ask(1, 2, "quiet 150\n") + answer(1) + run() + CHECK + run()
                            + answer(0) + run() + CHECK + run() + ANSWERS,
    "stranger-other-nonce-short-reads": connect(APP) + ask(0, 1, "auto\n") + connect(STRANGER) + reads(1, 2, 5) + at_most(1, 11) + send(1, "manual 0 0\n")
                                        + answer_of(1, 0) + execs(1) + run(0) * 12 + CHECK + run() + ANSWERS,
    "stranger-after-app": connect(APP) + exchange(0, 1, "quiet 150\n") + connect(STRANGER) + exchange(1, 2, "quiet off\n"),
    "stranger-asks-twice": connect(STRANGER) * 2 + exchange(0, 2, "auto\n") + exchange(1, 2, "manual 0 0\n"),  # the same process: its no is not remembered as a yes
}

here = os.path.join(os.path.dirname(os.path.abspath(__file__)), "corpus", "sock")
for name, data in SEEDS.items():
    with open(os.path.join(here, name), "wb") as f: f.write(data)
print(f"{len(SEEDS)} inputs written to {here}")
