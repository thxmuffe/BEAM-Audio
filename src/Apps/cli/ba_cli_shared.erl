%% One optional host per CLI home. Only launch requests use this loopback
%% socket. Commands still go to the individual Device's private endpoint.
-module(ba_cli_shared).
-export([launch/3,boot/0]).

record() -> filename:join(ba_cli_store:home(),"shared-vm.json").

launch(Name,Instance,Start) ->
    Request=#{<<"method">> => <<"launch">>,name => list_to_binary(Name),device => list_to_binary(Instance)},
    case ask(Request) of
        ok -> ok;
        absent -> Start(),wait(Request,100)
    end.

wait(_,0) -> error(host_timeout);
wait(Request,N) ->
    timer:sleep(100),
    case ask(Request) of ok -> ok;absent -> wait(Request,N-1) end.

ask(Request) ->
    case file:read_file(record()) of
        {error,enoent} -> absent;
        {ok,<<>>} -> absent;
        {ok,B} ->
            case swarm_cli_device:call(json:decode(B),Request) of
                {ok,#{<<"error">> := null}} -> ok;
                {error,econnrefused} ->
                    case file:read_file(record()) of {ok,B} -> ba_cli_store:remove(record());_ -> ok end,
                    absent;
                _ -> error(launch_failed)
            end
    end.

boot() ->
    [Root,Home]=init:get_plain_arguments(),
    true=os:putenv("BA_CLI_HOME",Home),
    ba_cli_device:defaults(Root),
    ok=application:load(ba_device),
    {ok,Apps}=application:get_key(ba_device,applications),
    [{ok,_}=application:ensure_all_started(App) || App <- Apps],
    ok=swarm_device_sup:configure_logger(),
    ok=swarm_local_ip:configure(),
    {ok,_}=swarm_devices:start_link(),
    {ok,L}=gen_tcp:listen(0,[binary,{ip,{127,0,0,1}},{active,false},{packet,line},{packet_size,1024}]),
    {ok,Port}=inet:port(L),
    Token=swarm_hex:random(32),
    case ba_cli_store:write(record(),#{port => Port,instance => Token}) of
        ok -> try serve(L,Token,Root) after
            %% A test may have removed and re-created its home meanwhile.
            case file:read_file(record()) of
                {ok,B} -> case json:decode(B) of
                    #{<<"instance">> := Token} -> ba_cli_store:remove(record());
                    _ -> ok
                end;
                _ -> ok
            end
        end;
        {error,eexist} -> ok
    end,
    init:stop().

serve(L,Token,Root) ->
    case gen_tcp:accept(L,2000) of
        {ok,S} ->
            Reply=try
                {ok,Line}=gen_tcp:recv(S,0,1000),
                #{<<"instance">> := Token,<<"method">> := <<"launch">>,
                  <<"name">> := Name,<<"device">> := Instance}=json:decode(Line),
                start(Name,Instance,Root),#{error => null}
            catch _:_ -> #{error => failed} end,
            gen_tcp:send(S,[json:encode(Reply),$\n]),gen_tcp:close(S),
            serve(L,Token,Root);
        {error,timeout} ->
            case proplists:get_value(active,supervisor:count_children(swarm_devices)) of
                1 -> ok; %% only pg remains
                _ -> serve(L,Token,Root)
            end
    end.

start(Name,Instance,Root) ->
    N=binary_to_list(Name),Dir=ba_cli_store:dir(N),
    {ok,#{<<"instance">> := Instance,<<"beamvm">> := <<"shared">>}}=ba_cli_store:read(N),
    Launch=filename:join(Dir,"launch.json"),
    {ok,B}=file:read_file(Launch),
    #{<<"instance">> := Instance,<<"name">> := Name}=C=json:decode(B),
    ok=ba_cli_store:remove(Launch),
    %% Reuse the app's inspection policy and graph format. Reports query
    %% the payload provider for an existing engine without starting one.
    Providers=maps:from_list([{K,swarm_settings:component(K)} ||
                              K <- [session_reports,private_reads,stream_payload]]),
    {ok,D}=swarm_device:start_in(Name,Dir,Providers#{command_api => device_api}),
    try swarm_device:run(D,fun() ->
        Reply=case ba_cli_device:startup_session(C) of
            undefined -> #{};
            Command -> swarm_sessions:request(Command)
        end,
        Config=(maps:remove(<<"invitation">>,C))#{root => Root,dir => Dir,features => [],
            startup_error => maps:get(<<"error">>,Reply,null)},
        Sup=swarm_device_scope:ref(swarm_device_sup),
        {ok,_}=supervisor:start_child(Sup,swarm_cli_device:child_spec(Config))
    end)
    catch Class:Reason:Trace -> swarm_device:stop(D),erlang:raise(Class,Reason,Trace) end.
