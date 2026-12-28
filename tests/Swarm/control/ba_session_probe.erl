%% Disposable integration harness, never packaged as a runtime command endpoint.
-module(ba_session_probe).
-export([main/0]).

main() ->
    %% Errors (an audio engine's crash report among them) reach the Device's log file.
    logger:set_primary_config(level,case os:getenv("BA_TEST_VERBOSE") of false -> error;_ -> warning end),
    {ok,_} = application:ensure_all_started(crypto),
    {Pub,_} = swarm_authentication:identity(),
    Id = binary:encode_hex(Pub), Cap = binary:encode_hex(crypto:strong_rand_bytes(16)),
    emit(#{id => Id,mailbox => Cap}), loop(Id,Cap).
loop(Id,Cap) ->
    case io:get_line("") of
        %% Settings are written ?DELAY ms after a change; save them before halting.
        eof -> _=catch_flush(),halt(0);
        Line ->
            try command(json:decode(unicode:characters_to_binary(Line)),Id,Cap) of
                Result -> emit(Result)
            catch Class:Reason:Stack ->
                Tag = case Reason of T when is_tuple(T) -> element(1,T);A when is_atom(A) -> A;_ -> unknown end,
                emit(#{error => probe_command_failed,class => Class,reason => Tag,
                    functions => [<<(atom_to_binary(M))/binary,":",(atom_to_binary(F))/binary>> || {M,F,_,_} <- Stack]}) end,
            loop(Id,Cap)
    end.
command(#{<<"op">> := Op},_,_) when Op=:= <<"start_runtime">>;Op=:= <<"start_app">> ->
    ensure_started(),ba_device_state:snapshot();
command(#{<<"op">> := <<"chat_history">>},_,_) -> swarm_chat:history();
%% The app path: the same Device API the windows use (it also records Session memory).
%% Like the CLI and the apps: the app layer, so the audio worker runs.
command(#{<<"op">> := <<"configure_app">>},_,_) ->
    application:load(ba_device),result(ba_device_state:configure(#{platform => mac,consent => #{speaker => false,microphone => false,broadcast => false}}));
%% Through the Device's tabs, as the apps send it; follow the tab it names.
command(#{<<"op">> := <<"api">>,<<"request">> := Request},_,_) ->
    ensure_started(),follow(swarm_sessions:request(Request));
command(#{<<"op">> := <<"set_observer">>},_,_) ->
    application:set_env(ba_device,session_observer,true),#{ok => true};
command(#{<<"op">> := <<"disconnect_app">>},_,_) -> result(swarm_join:disconnect());
command(#{<<"op">> := <<"create">>,<<"receptions">> := URLs},_,_) ->
    start(#{<<"method">> => <<"create_session">>,<<"name">> => <<"Test gathering">>,<<"receptions">> => URLs});
command(#{<<"op">> := <<"join">>}=Request,_,_) ->
    start((maps:remove(<<"op">>,Request))#{<<"method">> => <<"join_session">>});
command(#{<<"op">> := Op}=Request,_,_) when Op=:= <<"create_session">>;Op=:= <<"join_session">> ->
    start((maps:remove(<<"op">>,Request))#{<<"method">> => Op});
command(#{<<"op">> := <<"leave_session">>},_,_) -> ensure_started(),result(swarm_join:leave());
command(#{<<"op">> := <<"session_status">>},_,_) -> ensure_started(),swarm_join:status();
command(#{<<"op">> := <<"lifecycle">>},_,_) ->
    ensure_started(),
    #{session => swarm_join:status(),transient_state => case swarm_session_scope:table(swarm_session_state) of undefined -> false;T -> ets:info(T,id)=/=undefined end,
      connections => map_size(swarm_reception_sup:connections()),
      %% The shared Reception socket may stay after Leave; its Session mailboxes may not.
      mailboxes => lists:sum([try map_size(maps:get(boxes,sys:get_state(P,1000),#{})) catch exit:_ -> 0 end
          || P <- maps:values(swarm_reception_sup:connections())]),
      live => [atom_to_binary(N) || N <- [swarm_session_runtime_sup,swarm_session,
        ba_session_device_sup,swarm_reads,swarm_clock_sup,swarm_clock,
        ba_audio_sup,ba_stream_host],is_pid(swarm_session_scope:whereis(N))]};
%% Saved return intent: a ban must leave no return link and no saved policy for it.
command(#{<<"op">> := <<"saved_sessions">>},_,_) ->
    ensure_started(),
    #{return_link => swarm_device_store:load(session_connection,undefined)=/=undefined,
      sessions => maps:keys(swarm_device_store:load(held_privileges,#{}))};
command(#{<<"op">> := <<"crash_session">>},_,_) -> exit(swarm_session_scope:whereis(swarm_session),kill),#{ok => true};
command(#{<<"op">> := <<"invite">>},_,_) -> result(swarm_session:invite(3600));
command(#{<<"op">> := <<"grant">>,<<"peer">> := Peer,<<"permissions">> := Ps},_,_) ->
    result(swarm_privileges:set(Peer,Ps));
command(#{<<"op">> := <<"answer_on_air_requests">>,<<"value">> := V},_,_) ->
    result(swarm_device_config:policy(on_air_requests,binary_to_existing_atom(V),#{}));
command(#{<<"op">> := <<"decline_privilege">>,<<"peer">> := Peer,<<"privilege">> := Name},_,_) ->
    result(swarm_privileges:decline(Peer,swarm_privileges:parse(Name)));
command(#{<<"op">> := <<"request_privilege">>,<<"privilege">> := Name},_,_) ->
    result(swarm_privileges:request(swarm_privileges:parse(Name)));
command(#{<<"op">> := <<"grant_privilege">>,<<"peer">> := Peer,<<"privilege">> := Name},_,_) ->
    result(swarm_privileges:give(Peer,swarm_privileges:parse(Name)));
command(#{<<"op">> := <<"take_privilege">>,<<"peer">> := Peer,<<"privilege">> := Name},_,_) ->
    result(swarm_privileges:take(Peer,swarm_privileges:parse(Name)));
command(#{<<"op">> := <<"ban">>,<<"peer">> := Peer,<<"banned">> := Banned},_,_) -> result(swarm_session:ban(Peer,Banned));
command(#{<<"op">> := <<"forget">>,<<"peer">> := Peer},_,_) -> result(swarm_session:forget(Peer));
%% The direct paths to neighbours: #{Peer => gathering | checking | connected}.
command(#{<<"op">> := <<"direct">>},_,_) -> swarm_direct_path:status();
command(#{<<"op">> := <<"reception_detach">>},_,_) -> result(swarm_reception:reset());
%% Every direct path lost at once, as after a network drop: the path worker
%% restarts (its supervisor restarts it) while membership keeps running.
%% Returns once membership has handled the restart.
command(#{<<"op">> := <<"restart_direct_paths">>},_,_) ->
    Old=swarm_session_scope:whereis(swarm_direct_path),exit(Old,kill),
    restarted(Old),_=sys:get_state(swarm_session_scope:ref(swarm_session)),#{ok => true};
%% What the gossip process holds: record count per topic and refusals.
command(#{<<"op">> := <<"gossip">>},_,_) ->
    S=sys:get_state(swarm_session_scope:ref(swarm_gossip)),
    #{topics => maps:fold(fun({_,_,Topic},_,Acc) -> Acc#{Topic => maps:get(Topic,Acc,0)+1} end,#{},maps:get(records,S)),
      rejected => maps:get(rejected,S),peers => maps:get(peers,S),pending => map_size(maps:get(pending,S)),
      context => maps:get(context,S)=/=undefined};
%% Reception, this Device in the Session, the Devices whose gossip came in
%% (ms ago) and the records gossip refused.
command(#{<<"op">> := <<"snapshot">>},_,_) ->
    #{reception => swarm_reception:status(),membership => swarm_session:status(),heard => swarm_gossip_heard:heard(),
      rejected => maps:get(rejected,sys:get_state(swarm_session_scope:ref(swarm_gossip))),
      node => atom_to_binary(node()),nodes => [atom_to_binary(N) || N <- nodes()],
      children => lists:sort([atom_to_binary(N) || {N,_,_,_} <- supervisor:which_children(swarm_device_sup),is_atom(N)])};
%% A signed read and its signed answer blocks (swarm_reads).
command(#{<<"op">> := <<"capabilities">>,<<"peer">> := Peer},_,_) ->
    result(swarm_reads:read(Peer,#{<<"read">> => <<"capabilities">>,<<"metrics">> => false},7000));
%% An explicit fresh neighbours-only promise (playback state; Step picks one of six
%% different values), after the test connects its UDP links.
command(#{<<"op">> := <<"announce">>,<<"step">> := Step},_,_) ->
    {Playing,Failed,Started}=lists:nth(Step,[{false,false,false},{true,false,false},{false,true,false},{true,true,false},{true,false,true},{true,true,true}]),
    result(swarm_gossip:promise(<<"playback">>,#{<<"playing">> => Playing,<<"failed">> => Failed,<<"started">> => Started}));
%% The playback promises this Device holds from others, by Device.
command(#{<<"op">> := <<"playback_values">>},_,_) -> swarm_gossip:values(<<"playback">>);
%% Local harness access only: a forged record (another key's signature), an
%% uninvited one (no valid join certificate) and an envelope that does not
%% open, all sent through an established test link. Each is refused and counted.
command(#{<<"op">> := <<"attack">>,<<"peer">> := Peer},Id,_) ->
    {ok,#{session := Session,invitation := Invitation,join := Join,envelope := Key}}=swarm_session:current(),
    Ctx=#{session => Session,invitation => Invitation,join => Join},
    {_,FakePriv}=crypto:generate_key(eddsa,ed25519),
    {StrangerPub,StrangerPriv}=crypto:generate_key(eddsa,ed25519),Stranger=binary:encode_hex(StrangerPub),
    Facts=#{<<"playing">> => true,<<"failed">> => false,<<"started">> => false},
    Now=erlang:system_time(millisecond),
    Forged=swarm_gossip_record:sign(Ctx,Id,FakePriv,{Id,<<"playback">>,Facts},Now),
    Uninvited=swarm_gossip_record:sign(Ctx#{join := binary:copy(<<"0">>,128)},Stranger,StrangerPriv,{Stranger,<<"playback">>,Facts},Now),
    Seal=fun(P) -> swarm_gossip_seal:seal(Key,Session,#{<<"kind">> => <<"river">>,<<"record">> => {bytes,P}}) end,
    Wires=[Seal(Forged),Seal(Uninvited),crypto:strong_rand_bytes(64)],
    [ok=swarm_direct_path:send(Peer,W) || W <- Wires],
    #{ok => true};
command(#{<<"op">> := <<"clock_snapshot">>},_,_) -> swarm_clock:status();
command(#{<<"op">> := <<"clock_audio_ready">>},_,_) ->
    #{subscription => ba_subscription:clock_ready(swarm_clock:status(),undefined),
      presentation => case ba_response_time:presentation([]) of {ok,_} -> true;_ -> false end};
command(#{<<"op">> := <<"offset_set">>,<<"offset_ms">> := Value},_,_) -> result(ba_response_time:set(Value));
command(#{<<"op">> := <<"clock_restart">>},_,_) ->
    restart(swarm_clock),#{ok => true,initial => swarm_clock:status()};
command(#{<<"op">> := <<"backend_ids">>},_,_) ->
    %% Supervisor reports include child start arguments. Identity must be loaded
    %% inside each relay, never supplied in its child specification.
    {_,Private} = swarm_authentication:identity(),
    [begin {ok,Spec} = supervisor:get_childspec(swarm_reception_sup,URL),
        nomatch = binary:match(term_to_binary(Spec),Private)
     end || URL <- maps:keys(swarm_reception_sup:connections())],
    #{processes => maps:from_list([{atom_to_binary(N),list_to_binary(pid_to_list(swarm_session_scope:whereis(N)))} || N <-
        [swarm_reception,swarm_session,ba_session_device_sup,swarm_reads,swarm_clock]])};
command(#{<<"op">> := <<"reception_crash">>,<<"reception">> := URL},_,_) ->
    P = maps:get(URL,swarm_reception_sup:connections()),exit(P,kill),#{ok => true};
command(_,_,_) -> #{ok => false,error => <<"unknown_probe_command">>}.
restarted(Old) ->
    case swarm_session_scope:whereis(swarm_direct_path) of
        New when is_pid(New),New=/=Old -> ok;
        _ -> timer:sleep(10),restarted(Old)
    end.
ensure_started() -> _=ensure_started(#{}),ok.
ensure_started(Options) ->
    case whereis(swarm_device_sup) of
        undefined ->
            application:load(ba_device),
            %% A test's local time server (local_sntp.py), else the system clock.
            application:set_env(ba_device,clock_reference,case os:getenv("BA_TEST_SNTP_PORT") of
                false -> system;
                Port -> {ntp,"127.0.0.1",list_to_integer(Port)}
            end),
            case os:getenv("BA_TEST_NEIGHBOUR_TARGET") of
                "1" -> application:set_env(ba_device,neighbour_target,1);
                _ -> ok
            end,
            case os:getenv("BA_TEST_LOOPBACK_ICE") of
                "1" ->
                    application:set_env(ba_device,direct_stun_urls,[]),
                    os:putenv("BA_LOCAL_IP","127.0.0.1");
                _ -> ok
            end,
            {ok,Reply} = beamaudio:start(Options),
            %% Like every app and the CLI: work in the Device's first tab.
            #{sessions := [#{id := Tab}|_]} = swarm_sessions:request(#{<<"method">> => <<"list_sessions">>}),
            ok = swarm_session_scope:enter(Tab),follow(Reply);
        _ ->
            case maps:find(session,Options) of
                {ok,Request} -> follow(swarm_sessions:request(Request#{<<"session">> => swarm_session_scope:current()}));
                error -> #{}
            end
    end.
follow(Reply) ->
    case maps:get(session_id,Reply,null) of Tab when is_binary(Tab) -> ok=swarm_session_scope:enter(Tab);_ -> ok end,
    Reply.
start(Request) ->
    case ensure_started(#{session => Request}) of
        #{<<"error">> := null} -> result(ok);
        #{<<"error">> := Error} -> result({error,Error})
    end.
result(ok) -> #{ok => true};
result({ok,V}) -> #{ok => true,value => V};
result({error,R}) -> #{error => R}.
emit(Value) -> io:put_chars([json:encode(Value),$\n]).

restart(Module) ->
    Old = swarm_session_scope:whereis(Module),Ref = monitor(process,Old),exit(Old,kill),
    receive {'DOWN',Ref,process,Old,_} -> ok after 1000 -> error(owner_not_down) end,
    await_owner(Module,Old,100).
await_owner(_,_,0) -> error(owner_not_restarted);
await_owner(Module,Old,N) ->
    case swarm_session_scope:whereis(Module) of
        New when is_pid(New),New=/=Old -> _ = gen_server:call(New,test_ready),ok;
        _ -> receive after 10 -> await_owner(Module,Old,N-1) end
    end.

catch_flush() -> case whereis(swarm_settings) of undefined -> ok;_ -> swarm_settings:flush() end.
