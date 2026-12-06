%% Disposable integration harness, never packaged as a runtime command endpoint.
-module(ba_session_probe).
-export([main/0,crash_child/0]).
-include_lib("runtime_tools/include/observer_backend.hrl").
crash_child() -> {ok,spawn_link(fun() -> receive crash -> exit({badmatch,<<"PRIVATE_EXCEPTION">>}) end end)}.

main() ->
    %% Errors (an audio engine's crash report among them) reach the Device's log file.
    logger:set_primary_config(level,case os:getenv("BA_TEST_VERBOSE") of false -> error;_ -> warning end),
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
command(#{<<"op">> := Op},_,_) when Op=:= <<"start_runtime">>;Op=:= <<"start_app">> ->
    ensure_started(),ba_device_state:snapshot();
command(#{<<"op">> := <<"chat_history">>},_,_) -> ba_chat:history();
%% The app path: the same Device API the windows use (it also records Session memory).
%% Like the CLI and the apps: the app layer, so the audio worker runs.
command(#{<<"op">> := <<"configure_app">>},_,_) ->
    application:load(ba_device),result(ba_device_state:configure(#{platform => mac,consent => #{speaker => false,microphone => false,broadcast => false}}));
command(#{<<"op">> := <<"load_audio_configure">>},_,_) ->
    application:load(ba_device),
    ok=ba_device_state:configure(#{platform => mac}),
    ok=application:set_env(ba_device,broadcast_capture_source,<<"tone">>),
    #{ok => true};
command(#{<<"op">> := <<"load_audio_record">>,<<"path">> := Path},_,_) ->
    ba_stream_trace:start(Path);
command(#{<<"op">> := <<"load_audio_worker_pause">>,<<"paused">> := Paused},_,_) ->
    [{audio,Worker,worker,_}]=supervisor:which_children(ba_session_scope:ref(ba_session_device_worker_sup)),
    result(case Paused of true -> sys:suspend(Worker,1000);false -> sys:resume(Worker,1000) end);
command(#{<<"op">> := <<"load_network_workers_pause">>,<<"paused">> := Paused},_,_) ->
    Workers=[ba_session_scope:whereis(Name) || Name <- [ba_join,ba_session,ba_direct_path]],
    [ok=case Paused of true -> sys:suspend(Pid,1000);false -> sys:resume(Pid,1000) end || Pid <- Workers],
    result(ok);
command(#{<<"op">> := <<"load_audio_streams">>},_,_) ->
    case ba_published_state:read(ba_audio_receiver_state) of
        {ok,#{value := #{workers := Workers,connections := Connections}}} ->
            result({ok,#{workers => map_size(Workers),connections => map_size(Connections)}});
        unknown -> result({error,stream_state_unavailable})
    end;
command(#{<<"op">> := <<"connection_snapshot">>},_,_) -> result(ba_connection_map:snapshot());
command(#{<<"op">> := <<"local_connection_graph">>},_,_) ->
    {ok,Snapshot}=ba_connection_map:snapshot(),
    {ok,Graph}=ba_connection_map:merge([Snapshot]),
    result({ok,#{snapshot => Snapshot,graph => Graph}});
command(#{<<"op">> := <<"monitor_connection_graph">>,<<"path">> := Path,<<"t_max_ms">> := Max},_,_) ->
    case ba_device_api:request(#{<<"method">> => <<"monitor">>,<<"full_graph">> => true,<<"t_max_ms">> => Max}) of
        #{<<"error">> := null,<<"result">> := Frame} ->
            result(file:write_file(Path,[json:encode(Frame),$\n],[exclusive]));
        #{<<"error">> := Error} -> result({error,Error})
    end;
%% Snapshots arrive in a file, not as one large stdin line. Reports how long
%% the command waited to be read (sent_us is the harness's clock, the same
%% machine) and how long the merge took.
command(#{<<"op">> := <<"connection_graph">>,<<"snapshots_path">> := In,<<"path">> := Path,<<"sent_us">> := Sent},_,_) ->
    Got=erlang:system_time(microsecond),
    {ok,Bin}=file:read_file(In),
    case ba_connection_map:merge(json:decode(Bin)) of
        {ok,Graph} ->
            ok=file:write_file(Path,[json:encode(Graph),$\n],[exclusive]),
            result({ok,#{queued_ms => (Got-Sent) div 1000,work_ms => (erlang:system_time(microsecond)-Got) div 1000}});
        Error -> result(Error)
    end;
%% This Device's Monitor in follow mode: one frame a second appended to Path
%% until load_audio_stop. Each request renews the follow lease.
command(#{<<"op">> := <<"monitor_follow">>,<<"path">> := Path},_,_) ->
    Parent=self(),Scope=ba_session_scope:current(),
    %% A raw file belongs to the process that opened it; the Session scope is per process.
    Pid=spawn(fun() ->
        ok=ba_session_scope:enter(Scope),
        {ok,File}=file:open(Path,[write,raw,binary,exclusive]),Parent ! {self(),opened},follow_monitor(File)
    end),
    receive {Pid,opened} -> put(monitor_follow,Pid),#{ok => true} after 5000 -> exit(Pid,kill),#{error => monitor_follow_not_started} end;
%% This VM's statistics every 2 s, appended to Path until the VM exits.
command(#{<<"op">> := <<"vm_stats_follow">>,<<"path">> := Path},_,_) ->
    Parent=self(),
    Pid=spawn(fun() -> {ok,File}=file:open(Path,[write,raw,binary,exclusive]),Parent ! {self(),opened},follow_vm(File) end),
    receive {Pid,opened} -> put(vm_stats_follow,Pid),#{ok => true} after 5000 -> exit(Pid,kill),#{error => vm_stats_not_started} end;
command(#{<<"op">> := <<"load_audio_stop">>},_,_) ->
    [begin Ref=monitor(process,Pid),Pid ! stop,receive {'DOWN',Ref,process,Pid,_} -> ok after 5000 -> ok end end
     || Pid <- [erase(monitor_follow)],is_pid(Pid)],
    ba_stream_trace:stop();
%% Through the Device's tabs, as the apps send it; follow the tab it names.
command(#{<<"op">> := <<"api">>,<<"request">> := Request},_,_) ->
    ensure_started(),follow(ba_sessions:request(Request));
command(#{<<"op">> := <<"crash_test_worker">>},_,_) ->
    logger:set_primary_config(level,error),logger:set_handler_config(default,level,critical),
    {ok,Child}=supervisor:start_child(ba_session_scope:ref(ba_session_device_sup),
        #{id => ba_crash_test_child,start => {?MODULE,crash_child,[]},restart => temporary}),
    Child ! crash,#{ok => true};
command(#{<<"op">> := <<"set_observer">>},_,_) ->
    application:set_env(ba_device,session_observer,true),#{ok => true};
command(#{<<"op">> := <<"disconnect_app">>},_,_) -> result(ba_join:disconnect());
command(#{<<"op">> := <<"create">>,<<"receptions">> := URLs},_,_) ->
    start(#{<<"method">> => <<"create_session">>,<<"name">> => <<"Test gathering">>,<<"receptions">> => URLs});
command(#{<<"op">> := <<"join">>}=Request,_,_) ->
    start((maps:remove(<<"op">>,Request))#{<<"method">> => <<"join_session">>});
command(#{<<"op">> := Op}=Request,_,_) when Op=:= <<"create_session">>;Op=:= <<"join_session">> ->
    start((maps:remove(<<"op">>,Request))#{<<"method">> => Op});
command(#{<<"op">> := <<"leave_session">>},_,_) -> ensure_started(),result(ba_join:leave());
command(#{<<"op">> := <<"session_status">>},_,_) -> ensure_started(),ba_join:status();
command(#{<<"op">> := <<"lifecycle">>},_,_) ->
    ensure_started(),
    #{session => ba_join:status(),transient_state => case ba_session_scope:table(ba_session_state) of undefined -> false;T -> ets:info(T,id)=/=undefined end,
      connections => map_size(ba_reception_sup:connections()),
      %% The shared Reception socket may stay after Leave; its Session mailboxes may not.
      mailboxes => lists:sum([try map_size(maps:get(boxes,sys:get_state(P,1000),#{})) catch exit:_ -> 0 end
          || P <- maps:values(ba_reception_sup:connections())]),
      live => [atom_to_binary(N) || N <- [ba_session_runtime_sup,ba_session,
        ba_session_device_sup,ba_reads,ba_clock_sup,ba_clock,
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
%% Saved return intent: a ban must leave no return link and no saved policy for it.
command(#{<<"op">> := <<"saved_sessions">>},_,_) ->
    ensure_started(),
    #{return_link => ba_device_store:load(session_connection,undefined)=/=undefined,
      sessions => maps:keys(ba_device_store:load(held_privileges,#{}))};
command(#{<<"op">> := <<"crash_session">>},_,_) -> exit(ba_session_scope:whereis(ba_session),kill),#{ok => true};
command(#{<<"op">> := <<"invite">>},_,_) -> result(ba_session:invite(3600));
command(#{<<"op">> := <<"grant">>,<<"peer">> := Peer,<<"permissions">> := Ps},_,_) ->
    result(ba_privileges:set(Peer,Ps));
command(#{<<"op">> := <<"answer_on_air_requests">>,<<"value">> := V},_,_) ->
    result(ba_device_config:policy(on_air_requests,binary_to_existing_atom(V),#{}));
command(#{<<"op">> := <<"decline_privilege">>,<<"peer">> := Peer,<<"privilege">> := Name},_,_) ->
    result(ba_privileges:decline(Peer,ba_privileges:parse(Name)));
command(#{<<"op">> := <<"request_privilege">>,<<"privilege">> := Name},_,_) ->
    result(ba_privileges:request(ba_privileges:parse(Name)));
command(#{<<"op">> := <<"grant_privilege">>,<<"peer">> := Peer,<<"privilege">> := Name},_,_) ->
    result(ba_privileges:give(Peer,ba_privileges:parse(Name)));
command(#{<<"op">> := <<"take_privilege">>,<<"peer">> := Peer,<<"privilege">> := Name},_,_) ->
    result(ba_privileges:take(Peer,ba_privileges:parse(Name)));
command(#{<<"op">> := <<"ban">>,<<"peer">> := Peer,<<"banned">> := Banned},_,_) -> result(ba_session:ban(Peer,Banned));
command(#{<<"op">> := <<"forget">>,<<"peer">> := Peer},_,_) -> result(ba_session:forget(Peer));
%% Narrow reads for the load driver; no full Device snapshot per sample.
command(#{<<"op">> := <<"load_neighbours">>},_,_) ->
    case ba_session:current() of
        {ok,View} -> maps:with([session,neighbours],View);
        {error,Reason} -> #{error => Reason}
    end;
command(#{<<"op">> := <<"load_startup">>},_,_) ->
    maps:get(startup_result,sys:get_state(ba_session_scope:ref(ba_session)),#{});
%% The edges the river forwards on: every connected direct path.
command(#{<<"op">> := <<"load_udp_neighbours">>},_,_) ->
    case ba_session:current() of
        {ok,_} -> #{neighbours => ba_direct_path:connected()};
        {error,Reason} -> #{error => Reason}
    end;
%% This Device's UTC clock: whether and how often a time server answered.
command(#{<<"op">> := <<"load_clock">>},_,_) ->
    maps:with([state,source,ntp_readings,last_error,steps,corrections],ba_clock:status());
command(#{<<"op">> := <<"load_chat_send">>,<<"text">> := Text},_,_) ->
    result(ba_chat:send(Text));
%% One test-only timestamp at the chat worker, not at the Python poll.
command(#{<<"op">> := <<"load_chat_watch">>,<<"text">> := Text,<<"sender">> := From},_,_) ->
    Tracer=spawn(fun() -> load_chat_timestamp(undefined) end),
    true=register(ba_load_chat_timestamp,Tracer),
    1=erlang:trace_pattern({ba_chat,add,5},[{['_',From,Text,'_','_'],[],[]}],[local]),
    1=erlang:trace(ba_session_scope:whereis(ba_chat),true,[call,timestamp,{tracer,Tracer}]),
    #{ok => true};
command(#{<<"op">> := <<"load_chat_seen">>,<<"sender">> := From,<<"text">> := Text},_,_) ->
    Seen=lists:any(fun(M) -> maps:get(sender,M)=:=From andalso maps:get(text,M)=:=Text end,ba_chat:history()),
    Ref=make_ref(),
    ba_load_chat_timestamp ! {read,self(),Ref},
    receive {Ref,Us} -> #{seen => Seen,received_us => Us}
    after 1000 -> #{error => chat_trace_timeout} end;
%% The direct paths to neighbours: #{Peer => gathering | checking | connected}.
command(#{<<"op">> := <<"direct">>},_,_) -> ba_direct_path:status();
command(#{<<"op">> := <<"reception_detach">>},_,_) -> result(ba_reception:reset());
%% Every direct path lost at once, as after a network drop: the path worker
%% restarts (its supervisor restarts it) while membership keeps running.
%% Returns once membership has handled the restart.
command(#{<<"op">> := <<"restart_direct_paths">>},_,_) ->
    Old=ba_session_scope:whereis(ba_direct_path),exit(Old,kill),
    restarted(Old),_=sys:get_state(ba_session_scope:ref(ba_session)),#{ok => true};
%% What the gossip process holds: record count per topic and refusals.
command(#{<<"op">> := <<"gossip">>},_,_) ->
    S=sys:get_state(ba_session_scope:ref(ba_gossip)),
    #{topics => maps:fold(fun({_,_,Topic},_,Acc) -> Acc#{Topic => maps:get(Topic,Acc,0)+1} end,#{},maps:get(records,S)),
      rejected => maps:get(rejected,S),peers => maps:get(peers,S),pending => map_size(maps:get(pending,S)),
      context => maps:get(context,S)=/=undefined};
%% Reception, this Device in the Session, the Devices whose gossip came in
%% (ms ago) and the records gossip refused.
command(#{<<"op">> := <<"snapshot">>},_,_) ->
    #{reception => ba_reception:status(),membership => ba_session:status(),heard => ba_gossip:heard(),
      rejected => maps:get(rejected,sys:get_state(ba_session_scope:ref(ba_gossip))),
      node => atom_to_binary(node()),nodes => [atom_to_binary(N) || N <- nodes()],
      children => lists:sort([atom_to_binary(N) || {N,_,_,_} <- supervisor:which_children(ba_device_sup),is_atom(N)])};
%% A signed read and its signed answer blocks (ba_reads).
command(#{<<"op">> := <<"capabilities">>,<<"peer">> := Peer},_,_) ->
    result(ba_reads:read(Peer,#{<<"read">> => <<"capabilities">>,<<"metrics">> => false},7000));
%% An explicit fresh Device promise, after the test connects its UDP links.
command(#{<<"op">> := <<"announce">>,<<"name">> := Name},_,_) ->
    result(ba_gossip:promise(<<"device">>,#{<<"name">> => Name,<<"playback_control">> => null,<<"audio_error">> => false}));
%% Local harness access only: a forged record (another key's signature), an
%% uninvited one (no valid join certificate) and an envelope that does not
%% open, all sent through an established test link. Each is refused and counted.
command(#{<<"op">> := <<"attack">>,<<"peer">> := Peer},Id,_) ->
    {ok,#{session := Session,invitation := Invitation,join := Join,envelope := Key}}=ba_session:current(),
    Ctx=#{session => Session,invitation => Invitation,join => Join},
    {_,FakePriv}=crypto:generate_key(eddsa,ed25519),
    {StrangerPub,StrangerPriv}=crypto:generate_key(eddsa,ed25519),Stranger=binary:encode_hex(StrangerPub),
    Facts=#{<<"name">> => <<"Forged">>,<<"playback_control">> => null,<<"audio_error">> => false},
    Now=erlang:system_time(millisecond),
    Forged=ba_gossip_record:sign(Ctx,Id,FakePriv,{Id,<<"device">>,Facts},Now),
    Uninvited=ba_gossip_record:sign(Ctx#{join := binary:copy(<<"0">>,128)},Stranger,StrangerPriv,{Stranger,<<"device">>,Facts},Now),
    Seal=fun(P) -> ba_cose:encrypt0(Key,<<"beamaudio-gossip/v1:",Session/binary>>,
        ba_cose:encode(#{<<"kind">> => <<"river">>,<<"record">> => {bytes,P}})) end,
    Wires=[Seal(Forged),Seal(Uninvited),crypto:strong_rand_bytes(64)],
    [ok=ba_direct_path:send(Peer,W) || W <- Wires],
    #{ok => true};
command(#{<<"op">> := <<"clock_snapshot">>},_,_) -> ba_clock:status();
command(#{<<"op">> := <<"clock_audio_ready">>},_,_) ->
    #{subscription => ba_subscription:clock_ready(ba_clock:status(),undefined),
      presentation => case ba_clock:presentation([]) of {ok,_} -> true;_ -> false end};
command(#{<<"op">> := <<"offset_set">>,<<"offset_ms">> := Value},_,_) -> result(ba_response_time:set(Value));
command(#{<<"op">> := <<"clock_restart">>},_,_) ->
    restart(ba_clock),#{ok => true,initial => ba_clock:status()};
command(#{<<"op">> := <<"backend_ids">>},_,_) ->
    %% Supervisor reports include child start arguments. Identity must be loaded
    %% inside each relay, never supplied in its child specification.
    {_,Private} = ba_authentication:identity(),
    [begin {ok,Spec} = supervisor:get_childspec(ba_reception_sup,URL),
        nomatch = binary:match(term_to_binary(Spec),Private)
     end || URL <- maps:keys(ba_reception_sup:connections())],
    #{processes => maps:from_list([{atom_to_binary(N),list_to_binary(pid_to_list(ba_session_scope:whereis(N)))} || N <-
        [ba_reception,ba_session,ba_session_device_sup,ba_reads,ba_clock]])};
command(#{<<"op">> := <<"reception_crash">>,<<"reception">> := URL},_,_) ->
    P = maps:get(URL,ba_reception_sup:connections()),exit(P,kill),#{ok => true};
command(_,_,_) -> #{ok => false,error => <<"unknown_probe_command">>}.
restarted(Old) ->
    case ba_session_scope:whereis(ba_direct_path) of
        New when is_pid(New),New=/=Old -> ok;
        _ -> timer:sleep(10),restarted(Old)
    end.
ensure_started() -> _=ensure_started(#{}),ok.
ensure_started(Options) ->
    case whereis(ba_device_sup) of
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
            #{sessions := [#{id := Tab}|_]} = ba_sessions:request(#{<<"method">> => <<"list_sessions">>}),
            ok = ba_session_scope:enter(Tab),follow(Reply);
        _ ->
            case maps:find(session,Options) of
                {ok,Request} -> follow(ba_sessions:request(Request#{<<"session">> => ba_session_scope:current()}));
                error -> #{}
            end
    end.
follow(Reply) ->
    case maps:get(session_id,Reply,null) of Tab when is_binary(Tab) -> ok=ba_session_scope:enter(Tab);_ -> ok end,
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
    Old = ba_session_scope:whereis(Module),Ref = monitor(process,Old),exit(Old,kill),
    receive {'DOWN',Ref,process,Old,_} -> ok after 1000 -> error(owner_not_down) end,
    await_owner(Module,Old,100).
await_owner(_,_,0) -> error(owner_not_restarted);
await_owner(Module,Old,N) ->
    case ba_session_scope:whereis(Module) of
        New when is_pid(New),New=/=Old -> _ = gen_server:call(New,test_ready),ok;
        _ -> receive after 10 -> await_owner(Module,Old,N-1) end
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

follow_monitor(File) ->
    Line=case ba_device_api:request(#{<<"method">> => <<"monitor">>,<<"follow">> => true}) of
        #{<<"error">> := null,<<"result">> := Frame} -> json:encode(Frame);
        #{<<"error">> := Error} -> json:encode(#{error => Error})
    end,
    ok=file:write(File,[Line,$\n]),
    receive stop -> file:close(File) after 1000 -> follow_monitor(File) end.


%% OTP's own collectors: observer_backend:sys_info/0 (what Observer's System
%% tab shows) and etop's per-process sample; the five largest processes by memory.
follow_vm(File) ->
    Self=self(),observer_backend:etop_collect(Self),
    Procs=receive {Self,#etop_info{procinfo=P}} -> P after 1000 -> [] end,
    Info=observer_backend:sys_info(),
    Top=lists:sublist(lists:reverse(lists:keysort(#etop_proc_info.mem,Procs)),5),
    Line=#{at_ms => erlang:system_time(millisecond),
           vm => maps:from_list([{K,proplists:get_value(K,Info)} || K <- [run_queue,process_count,port_count,ets_count,
               atom_count,total,processes,binary,code,ets,atom]]),
           top_memory => [#{pid => list_to_binary(pid_to_list(Pid)),memory => Mem,message_queue => Mq,
                            name => iolist_to_binary(io_lib:format("~0p",[Name])),
                            function => iolist_to_binary(io_lib:format("~0p",[Cf]))}
                          || #etop_proc_info{pid=Pid,mem=Mem,mq=Mq,name=Name,cf=Cf} <- Top]},
    ok=file:write(File,[json:encode(Line),$\n]),
    timer:sleep(2000),follow_vm(File).

load_chat_timestamp(Us) ->
    receive
        {trace_ts,_,call,{ba_chat,add,_},{Mega,Sec,Micro}} when Us=:=undefined ->
            load_chat_timestamp((Mega*1000000+Sec)*1000000+Micro);
        {read,Pid,Ref} ->
            Pid ! {Ref,case Us of undefined -> null;_ -> Us end},load_chat_timestamp(Us);
        _ -> load_chat_timestamp(Us)
    end.
