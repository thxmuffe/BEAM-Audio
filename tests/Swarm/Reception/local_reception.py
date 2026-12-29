"""Local Reception fixture for integration tests: start_reception() runs Reception
on loopback; ERL is the Windows app runtime used to run test Devices."""
import os
from pathlib import Path
import subprocess
import sys
import time
import urllib.request

ROOT = Path(__file__).resolve().parents[3]
APP_ROOT = Path(os.environ.get("AVOIN_ROOT", ROOT.parent / "AVOIN"))
APP = APP_ROOT / 'builds/Windows/AVOIN'
import shutil
# Windows uses the app's bundled runtime; macOS the installed erl.
ERL = Path(os.environ.get('BA_TEST_ERL', APP / 'runtime/bin/erl.exe' if os.name == 'nt' else shutil.which('erl') or 'erl'))


# Only the comparison fixture installs this OTP observer. Count calls as
# handled, including unsuccessful deliveries. Never collect payloads or IDs.
COUNT_CALLS = """
Counts = counters:new(3, [atomics]),
Observe = fun(State, {in, {'$gen_call', _, {command, _, _, #{<<"op">> := Op}}}}, _) ->
                  I = case Op of <<"lookup">> -> 1; <<"send">> -> 2; _ -> 3 end,
                  counters:add(Counts, I, 1), State;
             (State, _, _) -> State
          end,
ok = sys:install(ba_reception_sessions, {Observe, ok}),
Path = os:getenv("RECEPTION_COUNTS"),
Loop = fun Poll() ->
    case file:read_file(Path ++ ".request") of
        {ok, Token} ->
            Data = [Token, [[" ", integer_to_list(counters:get(Counts,I))] || I <- [1,2,3]]],
            ok = file:write_file(Path ++ ".tmp", Data),
            ok = file:rename(Path ++ ".tmp", Path),
            file:delete(Path ++ ".request");
        _ -> ok
    end,
    timer:sleep(50), Poll()
end,
spawn(Loop).
"""


def start_reception(port, counts=None):
    paths = sorted((ROOT / 'builds/Swarm/Reception/default/lib').glob('*/ebin'))
    assert paths, 'Compile Reception first: services/reception/build.sh'
    env = {name: value for name, value in os.environ.items() if not name.startswith('BA_TURN_')}
    env.update(PORT=str(port), BA_RECEPTION_BIND='127.0.0.1')
    startup = '{ok,_}=application:ensure_all_started(reception,permanent).'
    if counts is not None:
        env["RECEPTION_COUNTS"] = str(counts)
        startup = startup[:-1] + ", " + COUNT_CALLS
    proc = subprocess.Popen([str(ERL), '-noshell', '-noinput', '-pa', *map(str, paths),
                             '-eval', startup], env=env,
                            stdout=None if '--verbose' in sys.argv else subprocess.DEVNULL,
                            stderr=None if '--verbose' in sys.argv else subprocess.DEVNULL)
    for _ in range(100):
        if proc.poll() is not None:
            raise RuntimeError('Reception startup failed')
        try:
            with urllib.request.urlopen(f'http://127.0.0.1:{port}/health', timeout=.2):
                return proc
        except OSError:
            time.sleep(.1)
    proc.kill()
    proc.wait()
    raise TimeoutError('Reception startup')
