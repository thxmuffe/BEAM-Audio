%% Disposable integration harness, never packaged as a runtime command endpoint.
-module(ba_session_control_probe).
-export([main/0,crash_child/0]).
crash_child() -> {ok,spawn_link(fun() -> receive crash -> exit({badmatch,<<"PRIVATE_EXCEPTION">>}) end end)}.

main() ->
    logger:set_primary_config(level,case os:getenv("BA_TEST_VERBOSE") of false -> critical;_ -> warning end),
    {ok,_} = application:ensure_all_started(crypto),
    {Pub,_} = ba_authentication:identity(),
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
command(#{<<"op">> := <<"start_runtime">>},_,_) -> ensure_started(),ba_app_session:snapshot();
command(#{<<"op">> := <<"chat_history">>},_,_) -> ba_session_chat:history();
%% The app path: the same Device API the windows use (it also records Session memory).
%% Like the CLI and the apps: the app layer, so the audio worker (which opens links) runs.
command(#{<<"op">> := <<"configure_app">>},_,_) ->
    application:load(ba_core),result(ba_app_session:configure(#{platform => mac,consent => #{speaker => false,microphone => false,broadcast => false}}));
command(#{<<"op">> := <<"debug_control">>},_,_) ->
    #{protocol := P}=sys:get_state(ba_session_scope:ref(ba_session_control)),
    #{peers => [binary:part(K,0,6) || K <- maps:keys(maps:get(peers,maps:get(policy,P,#{}),#{}))],
      deadline => maps:get(membership_deadline,P,none),now => erlang:monotonic_time(millisecond),
      links => [binary:part(K,0,6) || K <- maps:keys(maps:get(links,P,#{}))],
      control_pid => list_to_binary(pid_to_list(ba_session_scope:whereis(ba_session_control))),
      rejection => list_to_binary(io_lib:format("~p",[maps:get(last_rejection,sys:get_state(ba_session_scope:ref(ba_session_control)),none)])),
      diag => list_to_binary(io_lib:format("~p",[ba_diagnostics:view(sys:get_state(ba_session_scope:ref(ba_session_control)))])),
      config_hash => erlang:phash2(maps:get(config,sys:get_state(ba_session_scope:ref(ba_session_control)))),
      routes => erlang:phash2(maps:get(routes,maps:get(config,sys:get_state(ba_session_scope:ref(ba_session_control))))),
      revision => maps:get(revision,maps:get(policy,P,#{}),none),
      membership => case ba_session_membership:current() of
          {ok,#{policy := #{peers := Peers}}} -> [binary:part(K,0,6) || K <- maps:keys(Peers)];
          Other -> list_to_binary(io_lib:format("~p",[Other])) end};
command(#{<<"op">> := <<"debug_trace_start">>},_,_) ->
    Collector=spawn(fun() -> (fun Loop(Acc) -> receive {get,From} -> From ! {traced,lists:reverse(Acc)},Loop(Acc);
        {trace,_,call,{M,F,Args}} -> Loop([{M,F,length(Args),case {F,Args} of
            {handle_info,[Msg|_]} when is_tuple(Msg) -> element(1,Msg);{handle_info,[Msg|_]} when is_atom(Msg) -> Msg;
            {close_peer,[_,Reason|_]} -> Reason;{rejected,[Reason|_]} -> Reason;{reset,[Reason|_]} -> Reason;_ -> x end}|Acc]);
        _ -> Loop(Acc) end end)([]) end),
    register(ba_debug_collector,Collector),
    erlang:trace(ba_session_scope:whereis(ba_session_control),true,[call,{tracer,Collector}]),
    erlang:trace_pattern({ba_session_control,'_','_'},true,[local]),
    erlang:trace_pattern({ba_session_control_protocol,'_','_'},true,[local]),#{ok => true};
command(#{<<"op">> := <<"debug_trace_get">>},_,_) ->
    ba_debug_collector ! {get,self()},
    receive {traced,L} -> [list_to_binary(io_lib:format("~p:~p/~p ~p",[M,F,A,X])) || {M,F,A,X} <- L,
        not lists:member(F,[now_ms,hex,uint,exact,fresh,nonces,decode,put,format_status])] after 2000 -> [] end;
%% Through the Device's tabs, as the apps send it; follow the tab it names.
command(#{<<"op">> := <<"api">>,<<"request">> := Request},_,_) ->
    ensure_started(),Reply=ba_sessions:request(Request),
    case maps:get(session_id,Reply,null) of Tab when is_binary(Tab) -> ok=ba_session_scope:enter(Tab);_ -> ok end,
    Reply;
command(#{<<"op">> := <<"crash_test_worker">>},_,_) ->
    logger:set_primary_config(level,error),logger:set_handler_config(default,level,critical),
    {ok,Child}=supervisor:start_child(ba_session_scope:ref(ba_device_sup),
        #{id => ba_crash_test_child,start => {?MODULE,crash_child,[]},restart => temporary}),
    Child ! crash,#{ok => true};
command(#{<<"op">> := <<"set_observer">>},_,_) ->
    application:set_env(ba_core,session_observer,true),#{ok => true};
command(#{<<"op">> := <<"start_app">>},_,_) ->
    application:load(ba_core),application:set_env(ba_core,restore_session_on_start,true),
    ensure_started(),ba_app_session:snapshot();
command(#{<<"op">> := <<"disconnect_app">>},_,_) -> result(ba_session:disconnect());
command(#{<<"op">> := <<"create">>,<<"receptions">> := URLs},_,_) ->
    start(#{mode => create,name => <<"Test gathering">>,receptions => URLs});
command(#{<<"op">> := <<"join">>,<<"invitation">> := Link,<<"reception">> := Reception},_,_) ->
    start(#{mode => join,invitation => Link,reception => Reception});
command(#{<<"op">> := <<"create_session">>,<<"name">> := Name,<<"receptions">> := URLs},_,_) ->
    ensure_started(),result(ba_session:create(Name,URLs,undefined));
command(#{<<"op">> := <<"join_session">>,<<"invitation">> := Link},_,_) ->
    ensure_started(),result(ba_session:join(Link));
command(#{<<"op">> := <<"leave_session">>},_,_) -> ensure_started(),result(ba_session:leave());
command(#{<<"op">> := <<"kick_everyone">>},_,_) -> ensure_started(),result(ba_session:kick_everyone());
command(#{<<"op">> := <<"session_status">>},_,_) -> ensure_started(),ba_session:status();
command(#{<<"op">> := <<"lifecycle">>},_,_) ->
    ensure_started(),
    #{session => ba_session:status(),transient_state => case ba_session_scope:table(ba_session_state) of undefined -> false;T -> ets:info(T,id)=/=undefined end,
      connections => map_size(ba_reception_sup:connections()),
      %% The shared Reception socket may stay after Leave; its Session mailboxes may not.
      mailboxes => lists:sum([try map_size(maps:get(boxes,sys:get_state(P,1000),#{})) catch exit:_ -> 0 end
          || P <- maps:values(ba_reception_sup:connections())]),
      live => [atom_to_binary(N) || N <- [ba_session_runtime_sup,ba_session_membership,
        ba_device_sup,ba_session_control,ba_clock_sup,ba_clock,
        ba_audio_sup,ba_audio_receiver],is_pid(ba_session_scope:whereis(N))]};
%% Scheduler evidence (OTP system_monitor): which processes/ports held a
%% scheduler or garbage-collected for longer than 40 ms. Test diagnostics only.
command(#{<<"op">> := <<"vm_monitor">>},_,_) ->
    case whereis(ba_probe_vm_monitor) of
        undefined ->
            Pid=spawn(fun() -> vm_monitor(#{}) end),register(ba_probe_vm_monitor,Pid),
            erlang:system_monitor(Pid,[{long_schedule,40},{long_gc,40},busy_port]);
        _ -> ok
    end,#{ok => true};
command(#{<<"op">> := <<"vm_report">>},_,_) ->
    Ref=make_ref(),ba_probe_vm_monitor ! {report,self(),Ref},
    receive {Ref,R} -> R after 2000 -> #{error => timeout} end;
%% Saved return intent: Kick everyone must leave no return link and no saved policy for it.
command(#{<<"op">> := <<"saved_sessions">>},_,_) ->
    ensure_started(),
    #{return_link => ba_device_store:load(session_connection,undefined)=/=undefined,
      sessions => maps:keys(ba_device_store:load(saved_sessions,#{}))};
command(#{<<"op">> := <<"crash_session">>},_,_) -> exit(ba_session_scope:whereis(ba_session_membership),kill),#{ok => true};
command(#{<<"op">> := <<"invite">>},_,_) -> result(ba_session_membership:invite(3600));
command(#{<<"op">> := <<"grant">>,<<"peer">> := Peer,<<"permissions">> := Ps},_,_) ->
    result(ba_session_membership:grant(Peer,Ps));
command(#{<<"op">> := <<"answer_on_air_requests">>,<<"value">> := V},_,_) ->
    result(ba_device_config:policy(on_air_requests,binary_to_existing_atom(V),#{}));
command(#{<<"op">> := <<"decline_privilege">>,<<"peer">> := Peer,<<"privilege">> := Name},_,_) ->
    result(ba_session_membership:decline_privilege(Peer,ba_session_privileges:parse(Name)));
command(#{<<"op">> := <<"request_privilege">>,<<"privilege">> := Name},_,_) ->
    result(ba_session_membership:request_privilege(ba_session_privileges:parse(Name)));
command(#{<<"op">> := <<"grant_privilege">>,<<"peer">> := Peer,<<"privilege">> := Name},_,_) ->
    result(ba_session_membership:grant_privilege(Peer,ba_session_privileges:parse(Name)));
command(#{<<"op">> := <<"take_privilege">>,<<"peer">> := Peer,<<"privilege">> := Name},_,_) ->
    result(ba_session_membership:take_privilege(Peer,ba_session_privileges:parse(Name)));
command(#{<<"op">> := <<"revoke">>,<<"peer">> := Peer},_,_) -> result(ba_session_membership:revoke(Peer));
%% The direct paths to neighbours: #{Peer => gathering | checking | connected}.
command(#{<<"op">> := <<"direct">>},_,_) -> ba_direct:status();
%% What the gossip process holds: record count per topic and refusals.
command(#{<<"op">> := <<"gossip">>},_,_) ->
    S=sys:get_state(ba_session_scope:ref(ba_session_gossip)),
    #{topics => maps:fold(fun({_,_,Topic},_,Acc) -> Acc#{Topic => maps:get(Topic,Acc,0)+1} end,#{},maps:get(records,S)),
      rejected => maps:get(rejected,S),peers => maps:get(peers,S),pending => map_size(maps:get(pending,S)),
      context => maps:get(context,S)=/=undefined,trickle => maps:get(trickle,S),
      control => maps:get(diagnostics,ba_session_control:snapshot(),#{})};
command(#{<<"op">> := <<"snapshot">>},_,_) ->
    (ba_session_control:snapshot())#{node => atom_to_binary(node()),
        nodes => [atom_to_binary(N) || N <- nodes()],
        children => lists:sort([atom_to_binary(N) || {N,_,_,_} <- supervisor:which_children(ba_sup),is_atom(N)])};
command(#{<<"op">> := <<"connect">>,<<"peer">> := Peer},_,_) ->
    result(ba_session_control:connect(Peer));
command(#{<<"op">> := <<"capabilities">>,<<"peer">> := Peer},_,_) ->
    result(ba_session_control:read_capabilities(Peer));
command(#{<<"op">> := <<"attack">>,<<"peer">> := Peer},Id,_) ->
    %% Local harness access only: sign forbidden/replayed packets as the real sender.
    %% Same body fields as ba_session_control_protocol:outgoing/6.
    #{protocol := P,config := #{policy := #{session := Session,join := Join,revision := Revision}}} =
        sys:get_state(ba_session_scope:ref(ba_session_control)),
    #{instance := Link,seq := Seq} = P,
    Body = #{<<"v">> => 4,<<"from">> => Id,<<"to">> => Peer,<<"session">> => Session,
        <<"join">> => Join,<<"revision">> => Revision,
        <<"link">> => Link,<<"seq">> => Seq+1,<<"sent">> => os:system_time(millisecond),
        <<"request">> => binary:copy(<<"0">>,32),<<"op">> => <<"capabilities.read">>,<<"payload">> => #{}},
    Private = maps:get(private,P),
    Forbidden = ba_session_control_protocol:seal(Body#{<<"op">> => <<"unsupported.op">>},Private),
    {_FakePub,FakePriv} = crypto:generate_key(eddsa,ed25519),
    Forged = ba_session_control_protocol:seal(Body#{<<"op">> => <<"capabilities.read">>},FakePriv),
    Replay = ba_session_control_protocol:seal(Body#{<<"seq">> := 0,<<"op">> => <<"capabilities.read">>},Private),
    %% Reception frames are text: binary packets travel base64, like real ones.
    [ok = ba_reception:send(Peer,<<"session_control">>,base64:encode(Wire)) || Wire <- [Forbidden,Forged,Replay]],
    #{ok => true};
command(#{<<"op">> := <<"clock_snapshot">>},_,_) -> ba_clock:status();
command(#{<<"op">> := <<"clock_audio_ready">>},_,_) ->
    #{subscription => ba_subscription:clock_ready(ba_clock:status(),undefined),
      presentation => case ba_clock:presentation([]) of {ok,_} -> true;_ -> false end};
command(#{<<"op">> := <<"offset_set">>,<<"offset_ms">> := Value},_,_) -> result(ba_response_time:set(Value));
command(#{<<"op">> := <<"clock_restart">>},_,_) ->
    restart(ba_clock),#{ok => true,initial => ba_clock:status()};
command(#{<<"op">> := <<"control_reset">>},_,_) -> restart(ba_session_control),#{ok => true};
command(#{<<"op">> := <<"backend_ids">>},_,_) ->
    %% Supervisor reports include child start arguments. Identity must be loaded
    %% inside each relay, never supplied in its child specification.
    {_,Private} = ba_authentication:identity(),
    [begin {ok,Spec} = supervisor:get_childspec(ba_reception_sup,URL),
        nomatch = binary:match(term_to_binary(Spec),Private)
     end || URL <- maps:keys(ba_reception_sup:connections())],
    #{processes => maps:from_list([{atom_to_binary(N),list_to_binary(pid_to_list(ba_session_scope:whereis(N)))} || N <-
        [ba_reception,ba_session_membership,ba_device_sup,ba_session_control,ba_clock]]),
      links => maps:map(fun(_,V) -> maps:get(id,V) end,maps:get(links,maps:get(protocol,sys:get_state(ba_session_scope:ref(ba_session_control)))))};
command(#{<<"op">> := <<"reception_crash">>,<<"reception">> := URL},_,_) ->
    P = maps:get(URL,ba_reception_sup:connections()),exit(P,kill),#{ok => true};
command(#{<<"op">> := <<"renewal_prepare">>,<<"lease_ms">> := Lease},_,_) when Lease>=2000,Lease=<60000 ->
    application:load(ba_core),application:set_env(ba_core,control_session_lease_ms,Lease),#{ok => true};
command(#{<<"op">> := <<"block_handshakes">>},_,_) ->
    %% Test-only network fault: keep membership/time/data traffic, drop control
    %% handshakes and renewal proofs. Production code has no such bypass/switch.
    %% Deliveries go to the per-mailbox owner (one per Session scope) when one is
    %% registered, else to the connection's default owner; wrap every recipient.
    [sys:replace_state(P,fun(S) ->
        Owners=maps:get(mailbox_owners,S,#{}),
        Filters=maps:from_list([{O,spawn(fun() -> filter_handshakes(O) end)} || O <- lists:usort(maps:values(Owners))]),
        Default=maps:get(owner,S),
        S#{owner := spawn(fun() -> filter_handshakes(Default) end),
           mailbox_owners => maps:map(fun(_,O) -> maps:get(O,Filters) end,Owners)}
     end) || P <- maps:values(ba_reception_sup:connections())],
    #{ok => true};
command(_,_,_) -> #{ok => false,error => <<"unknown_probe_command">>}.
ensure_started() ->
    case whereis(ba_sup) of
        undefined ->
            application:load(ba_core),
            application:set_env(ba_core,clock_reference,system),
            {ok,_} = ba_runtime:start(),
            %% Like every app and the CLI: work in the Device's first tab.
            #{sessions := [#{id := Tab}|_]} = ba_sessions:request(#{<<"method">> => <<"list_sessions">>}),
            ok = ba_session_scope:enter(Tab);
        _ -> ok
    end.
start(Config) ->
    ensure_started(),
    result(ba_session:start(Config)).
result(ok) -> #{ok => true};
result({ok,V}) -> #{ok => true,value => V};
result({error,R}) -> #{error => R}.
emit(Value) -> io:put_chars([json:encode(Value),$\n]).

restart(Module) ->
    Old = ba_session_scope:whereis(Module),Ref = monitor(process,Old),exit(Old,kill),
    receive {'DOWN',Ref,process,Old,_} -> ok after 1000 -> error(owner_not_down) end,
    await_owner(Module,Old,100).
await_owner(_,_,0) -> error(owner_not_restarted);
await_owner(Module,Old,N) ->
    case ba_session_scope:whereis(Module) of
        New when is_pid(New),New=/=Old -> _ = gen_server:call(New,test_ready),ok;
        _ -> receive after 10 -> await_owner(Module,Old,N-1) end
    end.

filter_handshakes(Target) ->
    receive
        Message ->
            Drop = try
                {reception,_,{delivery,_,_,#{<<"type">> := <<"session_control">>,<<"packet">> := P}}} = Message,
                #{<<"body">> := B} = json:decode(P),#{<<"op">> := Op} = json:decode(base64:decode(B)),
                lists:member(Op,[<<"hello">>,<<"challenge">>,<<"proof">>,<<"ready">>,
                    <<"lease.request">>,<<"lease.challenge">>,<<"lease.proof">>,<<"lease.ready">>])
            catch _:_ -> false end,
            case Drop of true -> ok;false -> Target ! Message end,
            filter_handshakes(Target)
    end.
vm_monitor(Seen) ->
    receive
        {monitor,Who,Kind,Info} ->
            Key=iolist_to_binary([atom_to_list(Kind),":",culprit(Who),":",location(Kind,Info)]),
            Ms=case Kind of long_schedule -> proplists:get_value(timeout,Info,0);long_gc -> proplists:get_value(timeout,Info,0);_ -> 0 end,
            #{count := C,max_ms := M}=maps:get(Key,Seen,#{count => 0,max_ms => 0}),
            vm_monitor(Seen#{Key => #{count => C+1,max_ms => max(M,Ms)}});
        {report,From,Ref} -> From ! {Ref,Seen},vm_monitor(Seen)
    end.
culprit(P) when is_pid(P) ->
    case process_info(P,[registered_name,initial_call,dictionary]) of
        undefined -> "exited";
        I -> case proplists:get_value(registered_name,I) of
            N when is_atom(N),N=/=[] -> atom_to_list(N);
            _ -> {M,F,A}=case proplists:get_value('$initial_call',proplists:get_value(dictionary,I,[])) of
                     undefined -> proplists:get_value(initial_call,I);IC -> IC end,
                 io_lib:format("~p:~p/~p",[M,F,A])
        end
    end;
culprit(P) when is_port(P) -> case erlang:port_info(P,name) of {name,N} -> "port " ++ N;_ -> "port" end;
culprit(_) -> "other".
location(long_schedule,Info) ->
    case proplists:get_value(in,Info) of {M,F,A} -> io_lib:format("~p:~p/~p",[M,F,A]);_ -> "" end;
location(_,_) -> "".
catch_flush() -> case whereis(ba_settings) of undefined -> ok;_ -> ba_settings:flush() end.
