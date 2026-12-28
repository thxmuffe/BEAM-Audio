%% Optional OTP application, usable inside a Device or as a local socket client.
-module(ba_device_web_sup).
-behaviour(supervisor).
-export([start_link/1,init/1,origin/0,token/0,listen/2,unlisten/1]).

start_link(Options) -> supervisor:start_link({local,?MODULE},?MODULE,Options).

origin() ->
    iolist_to_binary(["http://127.0.0.1:",integer_to_list(ranch:get_port(ba_device_web))]).

token() ->
    [{token,Token}]=ets:lookup(ba_device_web_session,token),Token.

init(Options) ->
    Mode=maps:get(mode,Options,device),
    true=lists:member(Mode,[device,preview]),
    Token=binary:encode_hex(crypto:strong_rand_bytes(32)),
    %% Keep credentials out of listener specifications and supervisor reports.
    ets:new(ba_device_web_session,[named_table,protected,{read_concurrency,true}]),
    ets:insert(ba_device_web_session,{token,Token}),
    %% open: listen on every address and accept any Host. For a lab's Devices
    %% only; the page has full control of its Device and no login.
    Open=maps:get(open,Options,false),
    true=is_boolean(Open),
    State=Options#{mode => Mode,open => Open},
    ets:insert(ba_device_web_session,{options,State}),
    %% listen => false: a VM that hosts Devices and has none of its own. It adds
    %% one listener for each of them (listen/2).
    Listeners=case maps:get(listen,Options,true) of
        true -> [listener(ba_device_web,maps:get(port,Options,8766),State)];
        false -> []
    end,
    {ok,{#{strategy => one_for_one,intensity => 5,period => 10},Listeners}}.

%% The web app of one hosted Device (swarm_device) on its own port.
listen(Device,Port) ->
    [{options,State}]=ets:lookup(ba_device_web_session,options),
    case supervisor:start_child(?MODULE,listener({ba_device_web,Port},Port,State#{device => Device})) of
        {ok,_} -> ok;
        {ok,_,_} -> ok;
        {error,_}=Error -> Error
    end.
unlisten(Port) ->
    Id={ranch_embedded_sup,{ba_device_web,Port}},
    _=supervisor:terminate_child(?MODULE,Id),
    _=supervisor:delete_child(?MODULE,Id),
    ok.

%% Embed Ranch's listener in this application's supervision tree. Closing or
%% restarting the app therefore also closes/restarts its connections.
listener(Ref,Port,#{open := Open}=State) ->
    Dispatch=cowboy_router:compile([{'_',[{"/[...]",ba_device_web_handler,State}]}]),
    ranch:child_spec(Ref,ranch_tcp,
        #{socket_opts => [{ip,case Open of true -> {0,0,0,0};false -> {127,0,0,1} end},{port,Port}],
          connection_type => supervisor,num_acceptors => 4,max_connections => 64},
        cowboy_clear,#{connection_type => supervisor,env => #{dispatch => Dispatch},
                       idle_timeout => 25000,request_timeout => 25000}).
