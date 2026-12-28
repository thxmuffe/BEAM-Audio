"""Public CLI regression: long Chat lines and debug lines. A line longer than
one gossip record goes in parts and arrives whole, as one message; a debug line
(an assistant's reply) arrives as debug and is never run as a command; a line
over 16 parts is refused."""
import time

from cli_session import cli_session


def main():
    with cli_session("chat-lines", beamvm="shared") as cli:
        api, until = cli.api, cli.until

        cli.create("owner")
        cli.join("other")
        ids={name:api(name,'snapshot')['device'] for name in ('owner','other')}
        until('other',lambda s:s['session']['state']=='authorized')
        def seen(name,text):
            return [m for m in api(name,'snapshot')['messages'] if m.get('text')==text and m.get('sender')==ids['owner']]
        # A line of 7 parts: 4000 characters, 5000 bytes, cut only between characters.
        long='Ä'*1000+'abc'*1000
        assert 800*6<len(long.encode())<=800*7
        assert not api('owner','send',text=long)['error']
        until('other',lambda s:any(m.get('text')==long for m in s['messages']))
        [line]=seen('other',long)
        assert line.get('level') is None, line
        # A debug line is kept as debug, and is never run as a command.
        assert not api('owner','send',text='/calibrate',level='debug')['error']
        until('other',lambda s:any(m.get('text')=='/calibrate' for m in s['messages']))
        [debug]=seen('other','/calibrate')
        assert debug['level']=='debug', debug
        assert not any('calibration' in (m.get('text') or '') for m in api('owner','snapshot')['messages'])
        # Over 16 parts is refused, and nothing is sent.
        too_long='x'*12801
        assert api('owner','send',text=too_long)['error']
        time.sleep(1)
        assert not seen('other',too_long)
        print('PASS: public CLI Chat: a 5000-byte line arrives whole as one message; a debug line arrives as debug and is not run as a command; a line over 12800 bytes is refused')


if __name__ == "__main__":
    main()
