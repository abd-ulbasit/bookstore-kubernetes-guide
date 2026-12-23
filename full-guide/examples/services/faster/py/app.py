"""A small scoring service: GET /score?rows=N and GET /healthz (chapter 20.05).

The handler standardises each row's features against reference data, the way a
model server prepares inputs. SCORER=before recomputes the statistics of the
reference data for every value. SCORER=after computes them once at start.
"""

import asyncio
import os
import random
import statistics
import sys
from urllib.parse import parse_qs, urlsplit

WEIGHTS = (0.5, -0.3, 0.2)
_random = random.Random(20)
# One column of reference values per feature.
REFERENCE = [[_random.gauss(10 * (i + 1), i + 1) for _ in range(500)] for i in range(3)]
STATS = [(statistics.fmean(c), statistics.pstdev(c)) for c in REFERENCE]


def features(row):
    return (row % 17, row % 29, row % 41)


def score_before(row):
    total = 0.0
    for value, column, weight in zip(features(row), REFERENCE, WEIGHTS):
        mean = statistics.fmean(column)
        deviation = statistics.pstdev(column)
        total += weight * (value - mean) / deviation
    return total


def score_after(row):
    total = 0.0
    for value, (mean, deviation), weight in zip(features(row), STATS, WEIGHTS):
        total += weight * (value - mean) / deviation
    return total


SCORERS = {"before": score_before, "after": score_after}


def score_batch(scorer, rows):
    return sum(scorer(row) for row in range(rows))


def respond(target, scorer):
    url = urlsplit(target)
    if url.path == "/healthz":
        return 200, "ok\n"
    if url.path != "/score":
        return 404, "not found\n"
    try:
        rows = int(parse_qs(url.query)["rows"][0])
    except (KeyError, ValueError):
        return 400, "rows must be a number\n"
    if not 1 <= rows <= 1000:  # bound the work one request can ask for
        return 400, "rows must be between 1 and 1000\n"
    # Called directly on the event loop: nothing else runs until it returns.
    return 200, f"{score_batch(scorer, rows):.6f}\n"


async def handle(reader, writer, scorer):
    try:
        while True:
            head = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 30)
            method, target, _ = head.split(b"\r\n", 1)[0].decode("latin-1").split(" ", 2)
            status, body = respond(target, scorer) if method == "GET" else (405, "GET only\n")
            data = body.encode()
            writer.write(
                f"HTTP/1.1 {status} X\r\nContent-Length: {len(data)}\r\n\r\n".encode() + data
            )
            await writer.drain()
    except (asyncio.IncompleteReadError, asyncio.LimitOverrunError, TimeoutError, ValueError, ConnectionError):
        pass
    finally:
        writer.close()


async def serve(scorer, port):
    server = await asyncio.start_server(lambda r, w: handle(r, w, scorer), "0.0.0.0", port)
    async with server:
        await server.serve_forever()


if __name__ == "__main__":
    chosen = SCORERS[os.environ.get("SCORER", "before")]
    if "--once" in sys.argv:  # one batch and exit, for a tracing profiler
        print(f"{score_batch(chosen, 1000):.6f}")
    else:
        asyncio.run(serve(chosen, int(os.environ.get("PORT", "8000"))))
