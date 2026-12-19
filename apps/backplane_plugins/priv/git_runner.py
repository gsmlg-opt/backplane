"""Run one fixed Git argv in its own process group behind an Erlang port.

stdin is reserved for detecting the owning process's exit. No Git stderr,
environment, file contents or command lines are printed as diagnostics.
"""

import os
import resource
import selectors
import signal
import subprocess
import sys
import time

TIMEOUT, OUTPUT_LIMIT, SPACE_LIMIT, UNAVAILABLE = 240, 241, 242, 243


def within_budget(directory, budget):
    if directory:
        for root, _, files in os.walk(directory, followlinks=False):
            for name in files:
                try:
                    budget -= os.lstat(os.path.join(root, name)).st_size
                except FileNotFoundError:
                    continue  # Git moves objects atomically while fetching.
                if budget < 0:
                    return False
    return True


def transfer(proc, output, deadline, left, directory, budget):
    check_at = time.monotonic() + 0.1
    with selectors.DefaultSelector() as selector:
        selector.register(sys.stdin, selectors.EVENT_READ)
        selector.register(proc.stdout, selectors.EVENT_READ)
        while True:
            now = time.monotonic()
            if now >= deadline:
                return TIMEOUT
            if now >= check_at:
                if not within_budget(directory, budget):
                    return SPACE_LIMIT
                check_at = now + 0.1
            for key, _ in selector.select(min(deadline - now, 0.1)):
                if key.fileobj is sys.stdin:
                    return TIMEOUT  # The port owner disappeared.
                chunk = os.read(key.fd, 65536)
                if not chunk:
                    status = proc.wait(timeout=max(0, deadline - time.monotonic()))
                    if not within_budget(directory, budget):
                        return SPACE_LIMIT
                    return 0 if status == 0 else min(abs(status), 239)
                left -= len(chunk)
                if left < 0:
                    return OUTPUT_LIMIT
                output.write(chunk)


def main():
    ms, maximum, stdin, stdout, directory, budget = sys.argv[1:7]
    deadline = time.monotonic() + int(ms) / 1000
    budget = int(budget)
    if directory:
        _, hard = resource.getrlimit(resource.RLIMIT_FSIZE)
        resource.setrlimit(resource.RLIMIT_FSIZE, (budget, hard))
    with open(stdin or os.devnull, "rb") as source:
        output = open(stdout, "xb") if stdout else sys.stdout.buffer
        proc = subprocess.Popen(
            sys.argv[7:], stdin=source, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, start_new_session=True,
        )
        try:
            result = transfer(proc, output, deadline, int(maximum), directory, budget)
            output.flush()
            return result
        finally:
            if proc.returncode is None:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                proc.wait()


if __name__ == "__main__":
    try:
        sys.exit(main())
    except subprocess.TimeoutExpired:
        sys.exit(TIMEOUT)
    except (OSError, ValueError):
        sys.exit(UNAVAILABLE)
