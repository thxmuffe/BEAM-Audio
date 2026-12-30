"""Public CLI regression: a ban holder bans Devices, including the grant
holder, without being able to change privileges; others are refused. A banned
Device leaves, and the others do not take it back until it is unbanned."""
import time

import sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Apps/control"))
from cli_session import cli_session


def main():
    with cli_session("session-ban", beamvm="shared") as cli:
        api, until = cli.api, cli.until

        cli.create("creator")
        for name in ("banner", "target", "independent"):
            cli.join(name)
        ids={name:api(name,'snapshot')['device'] for name in ('creator','banner','target','independent')}
        for name in ids:
            until(name,lambda s:s['session']['state']=='authorized')
        denied=api('target','ban_device',device=ids['banner'],banned=True)
        assert denied['error']=='This Device may not ban Devices.'
        # Forget needs no privilege and stays on this Device.
        until('target',lambda s:ids['banner'] in s['connected_neighbours'])
        assert not api('target','forget_device',device=ids['banner'])['error']
        until('target',lambda s:ids['banner'] not in s['connected_neighbours'])
        assert cli.call('banner','neighbourhoods')['avoid']==[]
        def neighbours(*args):
            return cli.run('neighbours',*args,'--devicename','target')
        assert neighbours()['avoid']==[ids['banner']]
        assert api('target','snapshot')['avoided_neighbours']==[ids['banner']]
        prefs={'roles':[{'name':'nearby','count':2,'prefer':['proximity','responsiveness']}],
               'proximity':{ids['independent']:1}}
        assert cli.call('target','set_neighbourhoods',preferences=prefs)['exchange']
        assert neighbours('prefer',ids['banner'])['exchange']
        reset=neighbours('reset')
        assert reset['avoid']==[ids['banner']] and not reset['exchange']
        assert ids['banner'] not in api('target','snapshot')['connected_neighbours']
        assert neighbours('allow',ids['banner'][:12])['avoid']==[]
        assert api('banner','snapshot')['session']['state']=='authorized'
        assert not api('creator','grant_privilege',device=ids['banner'],privilege='ban')['error']
        until('banner',lambda s:'ban' in s['session']['privileges'])
        assert 'grant' not in api('banner','snapshot')['session']['privileges']
        assert api('banner','grant_privilege',device=ids['target'],privilege='grant')['error']=='Only a Device with the grant privilege can change privileges.'
        def connected(local, peer):
            until(local,lambda s:s.get('direct',{}).get(ids[peer],{}).get('state')=='connected')
        for target in ('target','creator'):
            # Forget closes a path. Authorization alone does not prove it has reopened.
            connected('banner',target)
            connected(target,'banner')
            assert not api('banner','ban_device',device=ids[target],banned=True)['error']
            until(target,lambda s:s['session']['state']=='idle')
            assert api('banner','snapshot')['session']['state']=='authorized'
            until('independent',lambda s,t=ids[target]:t in s.get('banned',[]) and t not in s.get('connected_this_run',[]))
        # A banned Device that rejoins is not taken back: nobody lists it.
        assert not api('target','join_session',invitation=cli.invitation)['error']
        end=time.monotonic()+5
        while time.monotonic()<end:
            for name in ('banner','independent'):
                assert ids['target'] not in [d['id'] for d in api(name,'snapshot')['devices']]
            time.sleep(.25)
        # Unban: the Device may come back.
        assert not api('banner','ban_device',device=ids['creator'],banned=False)['error']
        until('independent',lambda s:ids['creator'] not in s.get('banned',[]))
        assert not api('creator','join_session',invitation=cli.invitation)['error']
        until('creator',lambda s:s['session']['state']=='authorized')
        connected('independent','creator')
        print('PASS: public CLI ban holder bans Devices and the grant holder, stays in the Session, cannot change privileges; Forget is local; a banned Device is not taken back; return after Unban; a Device without ban is refused')


if __name__ == "__main__":
    main()
