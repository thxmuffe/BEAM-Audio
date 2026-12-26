%% One optional controller per Session, supervised alongside its audio controls.
%% Gossip only posts events. Commands and reads reply to the requesting client.
-module(ba_calibration).
-export([start_link/0,request/1,event/1,results/3]).

start_link() ->
    [ba_gossip:promise(<<"calibrates">>,true) || ba_calibration_player:can_play()],
    case application:get_env(ba_device,calibration_controller,ba_calibration_results) of
        none -> ignore;
        Controller -> Controller:start_link()
    end.

request(Command) ->
    case ba_session_scope:whereis(?MODULE) of
        undefined -> unavailable(Command);
        Pid -> gen_server:call(Pid,Command,8000)
    end.

unavailable(results) -> {ok,results(null,null,#{})};
unavailable(_) -> {error,<<"This build can play calibration sweeps but cannot start or configure a round.">>}.

event(Event) ->
    case ba_session_scope:whereis(?MODULE) of
        undefined -> playback(Event);
        Pid -> gen_server:cast(Pid,Event)
    end.

playback({record,Author,Id,Value}) -> ba_calibration_playback:receive_record(Author,Id,Value);
playback(_) -> ok.

results(Round,Map,Offsets) ->
    #{local => read_local(),session => Round,map => Map,offsets => Offsets,
      applied => ba_session_alignment:settings()}.

read_local() ->
    Home=ba_settings:env("HOME",ba_settings:env("USERPROFILE","")),
    case file:read_file(filename:join([Home,".beamaudio","calibration.json"])) of
        {ok,B} -> try json:decode(B) catch _:_ -> null end;
        _ -> null
    end.
