%% One optional controller per Session, supervised alongside its audio controls.
%% It starts rounds and decides what they mean. The core has none: it plays in the
%% rounds of others. An application installs its own with install/1.
%% Gossip only posts events. Commands and reads reply to the requesting client.
-module(ba_calibration).
-export([start_link/0,install/1,controller/0,request/1,event/1,results/3]).

start_link() ->
    [swarm_gossip:promise(<<"calibrates">>,true) || ba_calibration_player:can_play()],
    case controller() of
        none -> ignore;
        Controller -> Controller:start_link()
    end.

controller() -> application:get_env(ba_device,calibration_controller,none).

%% Module:start_link/0 registers ba_calibration in the Session. Saved Sessions can
%% be open before the application starts, so they get their controller now.
install(Module) ->
    ok=application:set_env(ba_device,calibration_controller,Module),
    [_=supervisor:restart_child(Sup,?MODULE) || Sup <- swarm_session_scope:all(ba_session_device_sup)],
    ok.

request(Command) ->
    case swarm_session_scope:whereis(?MODULE) of
        undefined -> unavailable(Command);
        Pid -> gen_server:call(Pid,Command,8000)
    end.

unavailable(results) -> {ok,results(null,null,#{})};
unavailable(_) -> {error,<<"This build can play calibration sounds but cannot start or configure a round.">>}.

event(Event) ->
    case Event of {record,_,_,Value} -> ba_calibration_player:hush(Value);_ -> ok end,
    case swarm_session_scope:whereis(?MODULE) of
        undefined -> playback(Event);
        Pid -> gen_server:cast(Pid,Event)
    end.

playback({record,Author,Id,Value}) -> ba_calibration_playback:receive_record(Author,Id,Value);
playback(_) -> ok.

results(Round,Map,Offsets) ->
    #{local => read_local(),session => Round,map => Map,offsets => Offsets,
      applied => ba_session_alignment:settings()}.

read_local() ->
    Home=swarm_settings:env("HOME",swarm_settings:env("USERPROFILE","")),
    case file:read_file(filename:join([Home,".beamaudio","calibration.json"])) of
        {ok,B} -> try json:decode(B) catch _:_ -> null end;
        _ -> null
    end.
