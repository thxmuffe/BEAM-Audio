"""Stdio client for the headless Session regression probe."""
import asyncio
import json

VM_FLAGS = ("+S", "1:1", "+A", "1", "+SDcpu", "1:1", "+SDio", "1")


class Device:
    def __init__(self, process):
        self.process = process
        self.attempts = 0

    async def read(self):
        while line := await self.process.stdout.readline():
            try:
                return json.loads(line)
            except ValueError:
                continue  # Ignore runtime logger lines.
        raise RuntimeError(f"Device ended without replying (exit {await self.process.wait()})")

    async def ask(self, op, **args):
        self.process.stdin.write(json.dumps(dict(op=op, **args)).encode() + b"\n")
        await self.process.stdin.drain()
        return await asyncio.wait_for(self.read(), timeout=20)
