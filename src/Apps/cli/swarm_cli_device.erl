%% One independent unnamed Device. The local owner-only socket exposes the same
%% allowlisted API as app pipes; it never accepts Erlang expressions or RPC.
-module(swarm_cli_device).
-behaviour(gen_server).
-export([child_spec/1,start_web/2,start_link/1,call/2,hold/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,format_status/1]).
-define(MAX_REQUEST,262144).
-define(MAX_REPLY,2000000).
-define(MAX_LIST_REPLY,16777216).
-ifdef(TEST).
-export([wait_for_collection/3]).
-endif.
child_spec(Config) ->
    #{id => ?MODULE,start => {?MODULE,start_link,[Config]},restart => transient}.
start_link(C) -> swarm_device_scope:start_link(?MODULE,C).
init({Device,C}) ->
    ok=swarm_device_scope:enter(Device,?MODULE),
    process_flag(trap_exit,true),
    {ok,L}=listen(C,[binary,{packet,line},{packet_size,?MAX_REQUEST},{buffer,?MAX_REQUEST},
        {active,false},{send_timeout,2000},{send_timeout_close,true}]),
    Parent=self(),
    A=spawn_link(fun() -> accept(L,Parent,C#{device => Device}) end),
    {ok,C#{listener => L,acceptor => A}}.
listen(#{<<"socket">> := Path},Opts) ->
    {ok,L}=gen_tcp:listen(0,[local,{ifaddr,{local,Path}}|Opts]),
    ok=file:change_mode(Path,8#600),{ok,L};
listen(#{dir := Dir},Opts) ->
    %% Loopback-only endpoint; publish its port in the existing process record
    %% so callers find it. Callers retry until the record names a port.
    {ok,L}=gen_tcp:listen(0,[{ip,{127,0,0,1}}|Opts]),{ok,Port}=inet:port(L),
    Record=filename:join(Dir,"running.json"),{ok,B}=file:read_file(Record),
    ok=ba_cli_store:replace(Record,(json:decode(B))#{<<"port">> => Port}),{ok,L}.
%% Each caller has its own process: one that is slow to answer or to read keeps
%% nobody else waiting. One bounded request per connection, framed as for apps.
accept(L,Parent,C) ->
    case gen_tcp:accept(L) of
        {ok,S} ->
            Pid=spawn(fun() -> receive go -> swarm_device:run(maps:get(device,C),fun() -> answer(S,Parent,C) end) after 5000 -> ok end end),
            _=gen_tcp:controlling_process(S,Pid),Pid ! go,
            accept(L,Parent,C);
        {error,closed} -> ok;
        {error,R} -> exit({accept_failed,R})
    end.
answer(S,Parent,C) ->
    case gen_tcp:recv(S,0,5000) of
        {ok,B} ->
            try
                Request=json:decode(B),
                Reply=case swarm_sessions:cancellable_collection(Request) of
                    true -> collection_reply(S,fun() -> reply(Request,C) end);
                    false -> reply(Request,C)
                end,
                ok=gen_tcp:send(S,[json:encode(Reply),$\n]),
                case {maps:get(<<"method">>,Request,<<>>),maps:get(error,Reply,invalid)} of
                    {<<"stop">>,null} -> gen_server:cast(Parent,stop);
                    %% Held: the Device ends with its holder's connection, however
                    %% the holder ends (also killed with its closed console window).
                    {<<"hold">>,null} -> held(S),gen_server:cast(Parent,stop);
                    _ -> ok
                end
            catch _:_ -> gen_tcp:send(S,[json:encode(#{error => <<"Local request failed.">>}),$\n]) end;
        _ -> ok
    end,
    gen_tcp:close(S).
%% Watch disconnects while a read-only request waits in the Session runtime.
collection_reply(Socket,Fun) ->
    ok=inet:setopts(Socket,[{active,once}]),
    {Pid,Ref}=swarm_session_scope:spawn_monitor(fun() -> exit({collection_reply,Fun()}) end),
    try wait_for_collection(Socket,Pid,Ref)
    after inet:setopts(Socket,[{active,false}]) end.
wait_for_collection(Socket,Pid,Ref) ->
    try
        receive
            {'DOWN',Ref,process,Pid,{collection_reply,Reply}} -> Reply;
            {'DOWN',Ref,process,Pid,_} -> error(collection_failed);
            {tcp_closed,Socket} -> error(closed);
            {tcp_error,Socket,_} -> error(closed);
            {tcp,Socket,_} -> error(unexpected_request_data)
        end
    after exit(Pid,kill),demonitor(Ref,[flush]) end.

held(S) ->
    case gen_tcp:recv(S,0) of
        {ok,_} -> held(S);
        {error,_} -> ok
    end.
handle_info({'EXIT',A,R},#{acceptor := A}=S) -> {stop,{acceptor_exit,R},S};
handle_info(_,S) -> {noreply,S}.
reply(#{<<"instance">> := I}=R,#{<<"instance">> := I}=S) ->
    Method=maps:get(<<"method">>,R,<<"snapshot">>),
    Reply=case Method of
        <<"stop">> -> #{error => null};
        <<"hold">> -> #{error => null};
        <<"start_web">> when map_get(device,S)=/=default -> #{error => <<"Web requires a separate VM.">>};
        <<"start_web">> -> start_web(maps:get(root,S),R);
        _ -> swarm_sessions:request(maps:remove(<<"instance">>,R))
    end,
    %% The optional service publishes its endpoint; native core releases must
    %% not import modules from a web application they do not package.
    WebURL=case whereis(ba_device_web_sup) of
        undefined -> null;
        _ -> persistent_term:get({ba_device_web,origin},null)
    end,
    Meta=#{observer => maps:get(<<"observer">>,S,false),name => maps:get(<<"name">>,S),instance => I,os_pid => list_to_binary(os:getpid()),node => atom_to_binary(node()),startup_error => maps:get(startup_error,S),can_start_web => maps:get(device,S)=:=default,web_url => WebURL,beamvm => maps:get(<<"beamvm">>,S,<<"separate">>)},
    Reply#{managed => maps:merge(Meta,maps:with([features],S))};
reply(_,_) -> #{error => <<"Device instance mismatch.">>}.
handle_call(_,_,S) -> {reply,ok,S}.
handle_cast(stop,S) ->
    swarm_sessions:disconnect_all(),
    case swarm_device:current() of
        default -> init:stop();
        Device -> spawn(fun() -> swarm_device:stop(Device) end)
    end,
    {stop,normal,S};
handle_cast(_,S) -> {noreply,S}.
terminate(Reason,S) ->
    gen_tcp:close(maps:get(listener,S)),
    case maps:find(<<"socket">>,S) of {ok,Path} -> ba_cli_store:remove(Path);error -> ok end,
    %% An abnormal endpoint exit is restarted by its local supervisor. Keep
    %% the instance record so the replacement can publish its new endpoint.
    case Reason of
        normal -> ba_cli_store:remove(filename:join(maps:get(dir,S),"running.json"));
        shutdown -> ba_cli_store:remove(filename:join(maps:get(dir,S),"running.json"));
        {shutdown,_} -> ba_cli_store:remove(filename:join(maps:get(dir,S),"running.json"));
        _ -> ok
    end,ok.
format_status(Status) -> maps:map(fun(state,S) -> maps:with([<<"name">>,startup_error],S);(log,_) -> [];(_,_) -> redacted end,Status).
call(Record,Request) ->
    %% Line mode can split lines at the receive-buffer boundary. Match the
    %% buffer to the existing reply bound so a large snapshot is one JSON line.
    MaxReply=reply_size(Request),
    case connect(Record,[binary,{packet,line},{packet_size,MaxReply},{buffer,MaxReply},{active,false}]) of
        {ok,S} ->
            try
                ok=gen_tcp:send(S,[json:encode(Request#{<<"instance">> => maps:get(<<"instance">>,Record)}),$\n]),
                case gen_tcp:recv(S,0,request_timeout(Request)+2000) of
                    {ok,B} -> try json:decode(B) of Reply -> {ok,Reply}
                              catch error:_ -> {error,invalid_response} end;
                    E -> E
                end
            after gen_tcp:close(S) end;
        E -> E
    end.
%% Hold the Device: it stops once the returned socket closes, which the OS does
%% when this process ends for any reason. Older Devices do not know hold.
hold(Record) ->
    case connect(Record,[binary,{packet,line},{packet_size,?MAX_REPLY},{buffer,?MAX_REPLY},{active,false}]) of
        {ok,S} ->
            ok=gen_tcp:send(S,[json:encode(#{<<"method">> => <<"hold">>,<<"instance">> => maps:get(<<"instance">>,Record)}),$\n]),
            Held=case gen_tcp:recv(S,0,20000) of
                {ok,B} -> try json:decode(B) of #{<<"error">> := null} -> true;_ -> false catch error:_ -> false end;
                _ -> false
            end,
            case Held of
                true -> {ok,S};
                false -> gen_tcp:close(S),{error,not_held}
            end;
        E -> E
    end.
connect(#{<<"socket">> := Path},Opts) when is_binary(Path) -> gen_tcp:connect({local,Path},0,[local|Opts],1000);
connect(#{<<"port">> := Port},Opts) when is_integer(Port) -> gen_tcp:connect({127,0,0,1},Port,Opts,1000);
connect(_,_) -> {error,endpoint_pending}.

%% These carry a row for every Device in the Session.
reply_size(#{<<"method">> := Method}) when Method=:=<<"session_devices">>;
        Method=:=<<"session_connection_graph">>; Method=:=<<"session_graph_watch">>; Method=:=<<"audio_endpoints">>; Method=:=<<"session_clocks">> -> ?MAX_LIST_REPLY;
reply_size(#{<<"method">> := <<"monitor">>,<<"t_max_ms">> := _}=R) when not is_map_key(<<"peer_limit">>,R) ->
    ?MAX_LIST_REPLY;
reply_size(_) -> ?MAX_REPLY.

%% A Quiescence request may intentionally wait longer than ordinary commands.
request_timeout(#{<<"method">> := M}) when M=:=<<"session_report">>;M=:=<<"audio_endpoints">>;M=:=<<"session_clocks">> -> 90000;
request_timeout(#{<<"method">> := <<"analysis_result">>,<<"timeout_ms">> := Ms})
        when is_integer(Ms),Ms>0,Ms=<120000 -> max(30000,Ms+5000);
request_timeout(#{<<"method">> := Method,<<"t_max_ms">> := Ms})
        when (Method=:=<<"session_devices">> orelse Method=:=<<"monitor">> orelse Method=:=<<"session_connection_graph">>),is_integer(Ms),Ms>0,Ms=<120000 -> max(20000,Ms+10000);
request_timeout(_) -> 20000.

%% Only the local Device owner can start the optional application. Resolve
%% executable code from the Device's own installation, never from the request.
%% A running service keeps what the request leaves out.
start_web(Root,Request) ->
    Current=case whereis(ba_device_web_sup) of
        undefined -> #{};
        _ -> case application:get_env(ba_device_web,options,#{}) of
            #{assets := Dir,port := Now} -> #{<<"assets">> => list_to_binary(Dir),<<"port">> => Now};
            _ -> #{}
        end
    end,
    case maps:merge(Current,Request) of
        #{<<"assets">> := Assets,<<"port">> := Port}
                when is_binary(Assets),is_integer(Port),Port>=0,Port=<65535 ->
            ensure_web(Root,filename:absname(binary_to_list(Assets)),Port);
        _ -> #{error => <<"Invalid web options.">>}
    end.

ensure_web(Root,Dir,Port) ->
    case filelib:is_regular(filename:join(Dir,"index.html")) of
        false -> #{error => <<"Missing web assets. Build the web UI or supply --assets DIR.">>};
        true ->
            Current=application:get_env(ba_device_web,options,#{}),
            Options=case Current of
                Map when is_map(Map) -> Map#{assets => Dir,port => Port};
                _ -> #{assets => Dir,port => Port}
            end,
            case {whereis(ba_device_web_sup),Current} of
                {undefined,_} -> launch_web(Root,Options);
                {_,#{assets := Dir,port := Port}} -> #{error => null};
                _ ->
                    case application:stop(ba_device_web) of
                        ok -> launch_web(Root,Options);
                        {error,_} -> #{error => <<"Cannot restart web service to apply the selected assets.">>}
                    end
            end
    end.

launch_web(Root,Options) ->
    code:add_pathsz(filelib:wildcard(filename:join([Root,"builds/Apps/webapp/default/lib","*","ebin"]))),
    application:set_env(ba_device_web,options,Options),
    case application:ensure_all_started(ba_device_web) of
        {ok,_} -> #{error => null};
        {error,_} -> #{error => <<"Cannot start web service. Check the web build, port and runtime.log.">>}
    end.
