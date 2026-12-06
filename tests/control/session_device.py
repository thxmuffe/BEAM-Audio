"""Stdio client for the headless Session regression probe."""
import asyncio
import json
import os

# Two dirty I/O schedulers: on Windows the probe's waiting stdin read holds
# one of them (prim_tty), and with only one, file I/O and direct paths stall.
VM_FLAGS = ("+S", "1:1", "+A", "1", "+SDcpu", "1:1", "+SDio", "2")


async def start(*command, env):
    """Start one probe VM. Its stdin is an ordinary pipe written from a thread:
    on Windows, asyncio's stdin pipe (an overlapped named pipe) never delivers
    a line to erl (2026-12-02), so every platform uses this one way."""
    read, write = os.pipe()
    try:
        process = await asyncio.create_subprocess_exec(*command, env=env, stdin=read,
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL)
    except BaseException:
        os.close(write)
        raise
    finally:
        os.close(read)
    return Device(process, write)


class Device:
    def __init__(self, process, stdin):
        self.process = process
        self.stdin = stdin
        self.attempts = 0
        self.lock = asyncio.Lock()

    async def read(self):
        while line := await self.process.stdout.readline():
            try:
                return json.loads(line)
            except ValueError:
                continue  # Ignore runtime logger lines.
        raise RuntimeError(f"Device ended without replying (exit {await self.process.wait()})")

    async def ask(self, op, **args):
        # A caller's deadline must not leave a late reply for the next command.
        task = asyncio.create_task(self._ask(op, args))
        task.add_done_callback(lambda done: None if done.cancelled() else done.exception())
        return await asyncio.shield(task)

    async def _ask(self, op, args):
        async with self.lock:
            await asyncio.to_thread(os.write, self.stdin, json.dumps(dict(op=op, **args)).encode() + b"\n")
            # A request that may run t_max_ms (a Monitor collection) gets that long too.
            return await asyncio.wait_for(self.read(), timeout=20 + args.get("t_max_ms", 0) / 1000)

    def close_input(self):
        if self.stdin is not None:
            os.close(self.stdin)
            self.stdin = None
