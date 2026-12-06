"""One real Session, 1,000 distinct headless Devices by default. Regression level (run-tests.py --all)."""
import argparse
import asyncio
import json
import os
from pathlib import Path
import secrets
import shutil
import socket
import statistics
import subprocess
import sys
import tempfile
from collections import Counter
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE.parent / "Reception"))
sys.path.insert(0, str(HERE))
import local_reception
from local_sntp import SntpServer
from session_device import VM_FLAGS, start as start_device
from machine_load import MachineLoad
import session_load_audio
from console_output import result_label

BATCH = 16

def memory_kib(path, field):
    try:
        for line in Path(path).read_text().splitlines():
            if line.startswith(field + ":"):
                return int(line.split()[1])
    except OSError:
        pass
    return None


def check_capacity(devices, target):
    """Refuse a launch that plainly won't fit, before spawning the full wave."""
    available = memory_kib("/proc/meminfo", "MemAvailable")
    try:
        # CI containers may share a much larger host than their memory budget.
        cgroup = Path("/sys/fs/cgroup")
        bounded = max(0, int((cgroup / "memory.max").read_text()) -
                      int((cgroup / "memory.current").read_text())) // 1024
        available = bounded if available is None else min(available, bounded)
    except (OSError, ValueError):
        pass
    samples = [memory_kib(f"/proc/{d.process.pid}/smaps_rollup", "Pss") or
               memory_kib(f"/proc/{d.process.pid}/status", "VmRSS") for d in devices[-BATCH:]]
    remaining = target - len(devices)
    if available is not None and samples and all(samples):
        # PSS apportions shared pages. Leave room for Session state and the host.
        needed = 1.5 * statistics.mean(samples) * remaining
        if needed > max(0, available - 512 * 1024):
            raise RuntimeError(f"Runner memory: {target} booted VMs need about {needed / 1024**2:.1f} GiB more; "
                               f"{available / 1024**2:.1f} GiB available. Use a larger runner or --devices.")
    elif available is not None and remaining and available < 1024 * 1024:
        raise RuntimeError("Runner has less than 1 GiB available; use a larger runner or --devices.")


async def exercise(args, paths, state, url, devices, sntp, load):
    erl = str(local_reception.ERL)
    born = time.monotonic()

    async def boot(index):
        env = dict(os.environ, BA_STATE_DIR=str(state / str(index)), BA_IDENTITY_SEED=secrets.token_hex(32).upper(),
                   BA_TEST_SNTP_PORT=str(sntp.port))
        if args.loopback_ice:
            env["BA_TEST_LOOPBACK_ICE"] = "1"
        if args.audio_seconds and index:  # Device 0, the Monitor, has no audio.
            env["BA_AUDIO_ENGINE"] = str(args.audio_engine)
        if args.loss:
            env["BA_TEST_LOSS"] = str(args.loss)
        # Each Device's log goes with the audio records, named by its id once known.
        log = args.audio_output / f"device-{index}.log" if args.audio_seconds else None
        device = await start_device(erl, *VM_FLAGS, "-noshell", "-pa", *map(str, paths), "-s", "ba_session_probe", "main",
                                    env=env, log=log)
        devices.append(device)
        device.id = (await asyncio.wait_for(device.read(), timeout=25))["id"]
        if log:
            log.rename(log.with_name(f"{device.id}.log"))
        if args.audio_seconds:
            if index:
                await session_load_audio.probe(device, "load_audio_configure")
            # This VM's own statistics every 2 s from OTP's collectors, until it exits.
            path = args.audio_output / f"{device.id}.vm.jsonl"
            await session_load_audio.probe(device, "vm_stats_follow", path=str(path))
            load.vm_files.append(path)
        await device.ask("start_runtime")
        return device

    # Device 0 is the Monitor: it creates the Session, follows it and merges
    # the graphs, and plays no audio. The others join it.
    total = args.devices + 1
    peers = []
    for first in range(0, total, BATCH):
        n = min(total, first + BATCH)
        peers.extend(await asyncio.gather(*(boot(i) for i in range(first, n))))
        print(f"Booted {n}/{total} Devices (the Monitor and {args.devices})", flush=True)
        check_capacity(peers, total)
    ids = {d.id for d in peers}
    if len(ids) != total:
        raise RuntimeError("A Device identity was reused")
    boot_s = time.monotonic() - born

    creator = monitor = peers[0]
    if not (reply := await creator.ask("create", receptions=[url])).get("ok"):
        raise RuntimeError(f"Create failed: {reply}")
    link = (await creator.ask("invite"))["value"]
    session = (await creator.ask("load_neighbours"))["session"]

    async def join(peer):
        return (await peer.ask("join", invitation=link, reception=url)).get("ok", False)

    start = time.monotonic()
    replies = await asyncio.wait_for(asyncio.gather(*(join(p) for p in peers[1:])), args.phase_timeout)
    joined = [creator, *(p for p, ok in zip(peers[1:], replies) if ok)]
    not_joined = [p.id for p, ok in zip(peers[1:], replies) if not ok]
    print(f"{result_label(not not_joined)}: Devices joined {len(joined)}/{total}", flush=True)
    if not_joined:
        print(f"  Devices not joined: {', '.join(not_joined)}", flush=True)
        return 1
    print("Checking each Device's signed peer exchange", flush=True)
    # Do not funnel the benchmark through the creator or hammer full snapshots.
    requests = asyncio.Semaphore(64)

    async def exchange(peer):
        peer.failure = "no answer to the neighbour read"
        local = await peer.ask("load_neighbours")
        if local.get("session") != session:
            peer.failure = f"not in the Session: {str(local)[:120]}"
            return False
        candidates = [n for n in local["neighbours"] if n in ids and n != peer.id]
        if not candidates:
            peer.failure = "no neighbours yet"
            return False
        # Rotate on failure instead of retrying the same neighbour forever.
        other = candidates[peer.attempts % len(candidates)]
        peer.attempts += 1
        peer.failure = f"no answer from neighbour {other[:12]} ({len(candidates)} neighbours)"
        reply = await peer.ask("capabilities", peer=other)
        peer.failure = f"neighbour {other[:12]} read failed: {str(reply)[:160]}"
        return reply.get("ok", False)

    async def converge(group, operation, end):
        reached = []
        async def check(peer):
            async with requests:
                remaining = end - time.monotonic()
                if remaining <= 0:
                    return False
                try:
                    if not await asyncio.wait_for(operation(peer), remaining):
                        return False
                except asyncio.TimeoutError:
                    return False
                observed = time.monotonic()
                if observed > end:
                    return False
                reached.append(observed)
                return True
        while group and time.monotonic() < end:
            group = [p for p, ok in zip(group, await asyncio.gather(*(check(p) for p in group))) if not ok]
            if group:
                await asyncio.sleep(min(1, max(0, end - time.monotonic())))
        return reached, group

    exchanges, no_exchange = await converge(joined, exchange, time.monotonic() + args.phase_timeout)
    print(f"{result_label(not no_exchange)}: Signed peer exchanges {len(exchanges)}/{total}", flush=True)
    if no_exchange:
        for p in no_exchange:
            print(f"  Device without signed exchange: {p.id[:12]}: {getattr(p, 'failure', 'not checked')}", flush=True)
        return 1

    # A non-creator also publishes; every other Device must see that same line.
    publisher = joined[-1]
    answer_s = {}
    async def links(peer):
        async with requests:
            started = time.monotonic()
            neighbours = (await peer.ask("load_udp_neighbours")).get("neighbours", [])
            answer_s[peer.id] = max(answer_s.get(peer.id, 0), time.monotonic() - started)
            return neighbours

    # UDP fanout needs an actual route. Signed reads can pass via Reception
    # before ICE connects; give the graph its own bounded setup window.
    ready_by = time.monotonic() + args.phase_timeout
    while True:
        # Each Device's answer counts on its own: one slow Device must not hide the rest.
        reads = {asyncio.create_task(links(p)): p.id for p in joined}
        done, pending = await asyncio.wait(reads, timeout=max(.001, ready_by - time.monotonic()))
        for task in pending:
            task.cancel()
        graph = {reads[task]: task.result() for task in done if not task.exception()}
        read_errors = Counter(f"{type(task.exception()).__name__}: {task.exception()}"[:200]
                              for task in done if task.exception())
        reachable, frontier = {publisher.id}, [publisher.id]
        for node in frontier:
            for neighbour in graph.get(node, []):
                if neighbour in graph and neighbour not in reachable:
                    reachable.add(neighbour)
                    frontier.append(neighbour)
        # Stop while there is still time for a whole round: a round cut short
        # by the deadline would replace this graph with an empty one.
        if len(reachable) == len(joined) or time.monotonic() + 1 >= ready_by:
            break
        await asyncio.sleep(.5)
    print(f"{result_label(len(reachable) == total)}: Devices reachable over UDP {len(reachable)}/{total}", flush=True)
    if len(graph) != total:
        print(f"  {total - len(graph)} Devices did not answer the neighbour read within "
              f"{args.phase_timeout:g}s; slowest answer {max(answer_s.values(), default=0):.1f}s", flush=True)
        for error, count in read_errors.most_common(3):
            print(f"  {count} reads failed: {error}", flush=True)
    if len(reachable) != total:
        if unreachable := sorted(set(graph) - reachable):
            print(f"  Devices unreachable from publisher: {', '.join(unreachable)}", flush=True)
        return 1
    print("Sending one chat line", flush=True)
    message = "load:" + secrets.token_hex(8)
    listeners = [p for p in joined if p is not publisher]
    # The probes share this host clock. Timestamp delivery inside each chat
    # worker, not when the harness gets around to asking about it.
    armed = await asyncio.gather(*(p.ask("load_chat_watch", sender=publisher.id, text=message) for p in listeners))
    if not all(reply.get("ok") for reply in armed):
        raise RuntimeError("Could not arm chat delivery timestamps")
    chat_start = time.monotonic()
    send_us = time.time_ns() // 1000
    if not (await publisher.ask("load_chat_send", text=message)).get("ok"):
        raise RuntimeError("Chat publisher could not send")
    delivery_seconds = {}
    async def seen(peer):
        result = await peer.ask("load_chat_seen", sender=publisher.id, text=message)
        if result.get("seen") and result["received_us"] is not None:
            seconds = (result["received_us"] - send_us) / 1_000_000
            if 0 <= seconds <= args.chat_timeout:
                delivery_seconds[peer.id] = seconds
                return True
        return False
    _, no_chat = await converge(listeners, seen, chat_start + args.chat_timeout)
    if no_chat:
        # A delivery just before the deadline can land between the last poll
        # and the cutoff. Take a final sample, judged by the recipient's time.
        async def sample(peer):
            async with requests:
                return await seen(peer)
        no_chat = [p for p, ok in zip(no_chat, await asyncio.gather(*(sample(p) for p in no_chat))) if not ok]
    print(f"{result_label(not no_chat)}: Chat recipients {len(delivery_seconds)}/{total - 1}", flush=True)
    if no_chat:
        print(f"  Devices without chat: {', '.join(p.id for p in no_chat)}", flush=True)
        return 1
    # Before teardown: every Device in the Session read UTC from the (local)
    # time server at least once, without a clock error.
    async def clock(peer):
        async with requests:
            return await peer.ask("load_clock")
    clocks = await asyncio.gather(*(clock(p) for p in joined))
    unsynced = [p.id for p, c in zip(joined, clocks) if not (c.get("ntp_readings", 0) >= 1 and c.get("last_error") is None)]
    print(f"{result_label(not unsynced)}: Clocks synchronized {len(joined)-len(unsynced)}/{total}", flush=True)
    if unsynced:
        print(f"  Devices without synchronized clocks: {', '.join(unsynced)}", flush=True)
        return 1
    def timing(values, origin):
        return ({"mean": round(statistics.mean(values) - origin, 3), "last": round(max(values) - origin, 3)}
                if values else None)
    print(json.dumps({"devices": total, "boot_s": round(boot_s, 3),
                      "join_accepted": len(joined), "signed_round_trips": len(exchanges),
                      "join_to_exchange_s": timing(exchanges, start),
                      "chat_received": len(delivery_seconds), "chat_expected": total - 1,
                      "udp_edges_at_send": sum(map(len, graph.values())),
                      "udp_reachable_at_send": len(reachable),
                      "chat_cutoff_s": args.chat_timeout,
                      "chat_delivery_s": timing(list(delivery_seconds.values()), 0),
                      "clock_synced": len(joined) - len(unsynced), "time_server_replies": sntp.replies,
                      "not_joined_sample": not_joined[:5],
                      "missing_exchange_sample": [p.id for p in no_exchange[:5]],
                      "missing_exchange_startup": await asyncio.gather(*(p.ask("load_startup") for p in no_exchange[:5])),
                      "missing_chat_sample": [p.id for p in no_chat[:5]],
                      "unsynced_clock_sample": unsynced[:5]}), flush=True)
    # The first Device to join goes on air; the Monitor follows from Device 0.
    audio_ok = not args.audio_seconds or await session_load_audio.exercise(
        joined, joined[1], args.audio_seconds, args.audio_output, args.loss, load, monitor)
    return 0 if audio_ok else 1


async def run(args, paths, state, url, sntp):
    devices = []
    # This machine's load, the test's processes and the Devices' VMs, printed every 5 s from boot.
    load = await MachineLoad(args.audio_output / "processes.jsonl" if args.audio_seconds else None).start(every=5)
    try:
        async with asyncio.timeout(args.timeout):
            return await exercise(args, paths, state, url, devices, sntp, load)
    finally:
        load.stop()
        for device in devices:
            device.close_input()
            if device.process.returncode is None:
                try:
                    device.process.terminate()
                except ProcessLookupError:
                    pass
        try:
            await asyncio.wait_for(asyncio.gather(*(d.process.wait() for d in devices)), timeout=5)
        except TimeoutError:
            for device in devices:
                if device.process.returncode is None:
                    try:
                        device.process.kill()
                    except ProcessLookupError:
                        pass
            await asyncio.gather(*(d.process.wait() for d in devices))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--loopback-ice", action="store_true", help="use real UDP on loopback; bypass interface discovery and public STUN")
    parser.add_argument("--devices", type=int, default=1000, help="Devices besides the Monitor, which creates the Session (default: 1000)")
    parser.add_argument("--phase-timeout", type=float, default=180, help="seconds per signed exchange and UDP graph setup phase (default: 180)")
    parser.add_argument("--chat-timeout", type=float, default=10, help="seconds from chat send to observed delivery (default: 10)")
    parser.add_argument("--audio-seconds", type=float, help="on-air observation window (default: 30 at 16 and 100 Devices, 0 otherwise)")
    parser.add_argument("--loss", type=int, default=0, help="percent of audio packets the publisher drops, first sends and resends alike, to exercise recovery (default: 0)")
    parser.add_argument("--audio-output", type=Path, help="new directory for the audio and gossip records")
    parser.add_argument("--timeout", type=float, default=2640, help="overall Device run budget in seconds (default: 44 min)")
    args = parser.parse_args()
    if args.audio_seconds is None:
        args.audio_seconds = 30 if args.devices in (16, 100) else 0
    if not (2 <= args.devices <= 4096 and 0 < args.phase_timeout < args.timeout <= 2640
            and 0 < args.chat_timeout < args.timeout and 0 <= args.audio_seconds < args.timeout and 0 <= args.loss <= 50):
        parser.error("use 2–4096 Devices, 0–50% loss and phase windows below the overall timeout (max 2640 seconds)")
    paths = sorted((ROOT / "builds/intermediates/control/default/lib").glob("*/ebin"))
    if not any((p / "ba_session.beam").is_file() for p in paths):
        parser.error("compile BEAM-Audio first (rebar3 compile)")
    probes = [HERE / "ba_session_probe.erl"]
    if args.audio_seconds:
        filename = "ba_audio_engine.exe" if os.name == "nt" else "ba_audio_engine"
        args.audio_engine = Path(os.environ.get("BA_AUDIO_ENGINE", ROOT / "builds/CLI" / filename)).resolve()
        if not args.audio_engine.is_file():
            parser.error(f"build the native audio engine first ({args.audio_engine})")
        if args.audio_output is None:
            artifacts = ROOT / "builds/test-artifacts"
            artifacts.mkdir(parents=True, exist_ok=True)
            args.audio_output = Path(tempfile.mkdtemp(prefix="session-load-audio-", dir=artifacts))
        else:
            args.audio_output = args.audio_output.resolve()
            args.audio_output.mkdir(parents=True)
        probes.append(HERE / "ba_stream_trace.erl")
    with tempfile.TemporaryDirectory(prefix="ba-session-load-") as directory:
        state = Path(directory)
        subprocess.run(["erlc", "-Werror", "-o", str(state), *map(str, probes)], check=True)
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        reception = local_reception.start_reception(port)
        sntp = SntpServer()
        try:
            return asyncio.run(run(args, [state, *paths], state, f"ws://127.0.0.1:{port}/reception", sntp))
        except (RuntimeError, TimeoutError, OSError) as exc:
            print(f"Load test incomplete: {str(exc) or type(exc).__name__}", file=sys.stderr)
            return 1
        finally:
            sntp.close()
            reception.terminate()
            try:
                reception.wait(timeout=5)
            except subprocess.TimeoutExpired:
                reception.kill()
                reception.wait()


if __name__ == "__main__":
    sys.exit(main())
