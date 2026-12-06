"""Stdio client for the headless Session regression probe."""
import asyncio
import json
import os

# Two dirty I/O schedulers: on Windows the probe's waiting stdin read holds
# one of them (prim_tty), and with only one, file I/O and direct paths stall.
VM_FLAGS = ("+S", "1:1", "+A", "1", "+SDcpu", "1:1", "+SDio", "2")


async def start(*command, env, log=None):
    """Start one probe VM. Its stdin is an ordinary pipe written from a thread:
    on Windows, asyncio's stdin pipe (an overlapped named pipe) never delivers
    a line to erl (2026-12-02), so every platform uses this one way.
    With log (a path), the VM's error output and logger lines (an audio engine's
    crash report among them) are kept there; otherwise they are dropped."""
    read, write = os.pipe()
    log = open(log, "ab", buffering=0) if log else None
    try:
        process = await asyncio.create_subprocess_exec(*command, env=env, stdin=read,
            stdout=asyncio.subprocess.PIPE, stderr=log or asyncio.subprocess.DEVNULL)
    except BaseException:
        os.close(write)
        if log:
            log.close()
        raise
    finally:
        os.close(read)
    return Device(process, write, log)


class Device:
    def __init__(self, process, stdin, log=None):
        self.process = process
        self.stdin = stdin
        self.log = log
        self.attempts = 0
        self.lock = asyncio.Lock()
        # Read the VM's output all the time, not only while awaiting a reply:
        # a crash report logged between commands is kept, and a full pipe
        # never stalls the VM.
        self.replies = asyncio.Queue()
        self.reader = asyncio.create_task(self._pump())

    async def _pump(self):
        while line := await self.process.stdout.readline():
            try:
                reply = json.loads(line)
            except ValueError:
                if self.log:
                    self.log.write(line)  # A runtime logger line.
                continue
            self.replies.put_nowait(reply)
        self.replies.put_nowait(None)

    async def read(self):
        if (reply := await self.replies.get()) is None:
            self.replies.put_nowait(None)  # Every later read fails the same way.
            raise RuntimeError(f"Device ended without replying (exit {await self.process.wait()})")
        return reply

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
