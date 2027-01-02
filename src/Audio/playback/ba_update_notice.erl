%% Says once that this Device now runs a new build: a Chat line, and two soft
%% notes if its speaker is playing, so that someone in the room hears which
%% Devices have updated. The build last announced is in the Device's settings
%% (announced_build); a Device without one announces its build too.
-module(ba_update_notice).
-behaviour(gen_server).
-export([start_link/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
-ifdef(TEST).
-export([news/2]).
-endif.
-define(LOOK_MS,3000).
%% After this many looks without a playing speaker, the line alone.
-define(LOOKS,40).
%% Two notes, quietly: at ms, Hz.
-define(NOTES,[[0,880],[180,1319]]).
-define(GAIN,0.12).
-define(SOUND_MS,450).

start_link() -> gen_server:start_link(swarm_scope:registration(?MODULE),?MODULE,[],[]).
init([]) ->
    case news(swarm_settings:app(build,"development"),swarm_settings:get(announced_build,none)) of
        {announce,Build} -> erlang:send_after(?LOOK_MS,self(),{look,1}),{ok,Build};
        nothing -> ignore
    end.
news("development",_) -> nothing;
news(Build,Build) -> nothing;
news(Build,_) -> {announce,Build}.

handle_call(_,_,Build) -> {reply,{error,unsupported},Build}.
handle_cast(_,Build) -> {noreply,Build}.
handle_info({look,N},Build) ->
    Playing=swarm_published_state:get(ba_audio_handler_state,[audio,speaker,state],none)=:=running,
    case swarm_membership:published_status() of
        #{state := authorized,id := Self} when Playing; N>=?LOOKS ->
            %% Another Session of this Device may have said it meanwhile.
            [announce(Self,Build,Playing) || swarm_settings:get(announced_build,none)=/=Build],
            {stop,normal,Build};
        _ ->
            erlang:send_after(?LOOK_MS,self(),{look,N+1}),
            {noreply,Build}
    end;
handle_info(_,Build) -> {noreply,Build}.

announce(Self,Build,Playing) ->
    ok=swarm_settings:put(announced_build,Build),
    swarm_chat:notice(update,Self,unicode:characters_to_binary(["is running a new version: ",Build,"."]),info),
    maybe
        true ?= Playing,
        Engine=swarm_scope:whereis(ba_audio_engine),
        true ?= is_pid(Engine),
        {ok,Now}=swarm_clock:session_time(erlang:monotonic_time(nanosecond)),
        gen_server:cast(Engine,{chime,Now+500000000,?SOUND_MS,
            [#{channel => C,gains => [?GAIN,?GAIN],late_ms => 0} || C <- [1,2]],?NOTES})
    else
        _ -> ok
    end.
