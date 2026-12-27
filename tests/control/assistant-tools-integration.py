"""Public CLI regression: the /ai assistant's tools. A Device describes what
its assistant may do (assistant_spec) and runs its tool calls itself
(assistant_tool): reads in any turn, actions only in a turn the owner started.
A ban asked for from someone's Chat message is refused and nobody is banned;
the same ban in the owner's turn goes through."""
import time

from cli_session import cli_session


def main():
    with cli_session("assistant-tools") as cli:
        api, until = cli.api, cli.until

        def tool(device_name,method,owner,**params):
            call=dict(name='device',arguments=dict(method=method,params=params),owner=owner)
            reply=api(device_name,'assistant_tool',call=call)
            assert reply['error'] is None, reply['error']
            return reply['result']

        cli.create("owner")
        cli.join("other")
        ids={name:api(name,'snapshot')['device'] for name in ('owner','other')}
        until('other',lambda s:s['session']['state']=='authorized')
        # What the assistant gets: two tools and every command, invitation left out.
        described=api('owner','assistant_spec')['result']
        assert [t['name'] for t in described['tools']]==['device','wait_for_chat']
        assert '- ban_device (action)' in described['instructions'] and '- invitation' not in described['instructions']
        # Reads run in any turn.
        assert tool('owner','snapshot',False)['ok']
        read=tool('owner','connection_graph',False)
        assert read['ok'], read
        # A ban from someone's Chat message: refused, nobody banned.
        refused=tool('owner','ban_device',False,device=ids['other'],banned=True)
        assert refused=={'ok':False,'error':'owner_only'}, refused
        assert tool('owner','invitation',True)=={'ok':False,'error':'unknown_command'}
        assert tool('owner','ban_device',True,device=ids['other'])['error']=='missing_params: banned'
        time.sleep(2)
        assert api('other','snapshot')['session']['state']=='authorized'
        assert ids['other'] not in api('owner','snapshot').get('banned',[])
        # The same ban in the owner's turn goes through, as the window's own would.
        done=tool('owner','ban_device',True,device=ids['other'],banned=True)
        assert done['ok'], done
        until('other',lambda s:s['session']['state']=='idle')
        print('PASS: public CLI assistant tools: spec has two tools and every command but invitation; reads run in any turn; a ban from a Chat turn is refused with owner_only and nobody is banned; the owner\'s ban goes through')


if __name__ == "__main__":
    main()
