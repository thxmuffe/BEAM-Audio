%% The Session's volume: one for everyone, and anyone may change it. Each
%% Device plays every stream and calibration's sweeps at it; its own volume
%% knob comes on top. Audio is always sent as it is.
%%
%% It is undefined until the first sound: the own volume of the Device that
%% broadcasts, opens its microphone or starts a calibration is where it starts. A key pressed before that only moves the Device's own.
%%
%% Follow volume changes, not levels: a volume key pressed on any Device (the
%% engine's volume_key events) moves the volume one step from where it stands,
%% never past 0 or 100, wherever that Device's own knob is. The Session is told
%% the new volume, never the step, so the newest record stands.
-module(ba_session_volume).
-behaviour(gen_server).
-behaviour(swarm_gossip_owners).
-export([start_link/0,current/0,start_at/1,step/1]).
-export([gossip_topic/1,gossip_event/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
-ifdef(TEST).
-export([stepped/2]).
-endif.
%% One volume key press, in percent: Apple's 16 steps over the whole range.
-define(STEP,6.25).

start_link() -> gen_server:start_link(swarm_session_scope:registration(?MODULE),?MODULE,[],[]).

%% In percent; none before the first sound.
-spec current() -> 0..100 | none.
current() -> {_,V}=newest(),V.
newest() ->
    case swarm_gossip:records(<<"volume_step">>) of
        [] -> {0,none};
        Records -> {R,_,V}=lists:max([{R,A,V} || #{revision := R,author := A,value := V} <- Records]),{R,V}
    end.

%% This Device is about to start a sound, with its own volume at V: the
%% Session's from now on, unless it has one.
-spec start_at(0..100) -> ok.
start_at(V) when is_integer(V),V>=0,V=<100 -> gen_server:call(swarm_session_scope:ref(?MODULE),{start_at,V}).

%% A volume key on this Device: Direction 1 up, -1 down.
-spec step(1 | -1) -> ok.
step(Direction) when Direction=:=1;Direction=:=-1 ->
    gen_server:cast(swarm_session_scope:ref(?MODULE),{step,Direction}).

%% Where one step from the standing volume goes: the next of the 16 steps up
%% or down, so presses never drift and 16 take full volume to silence. A volume
%% within half a percent of a step counts as on it.
stepped(V,Direction) ->
    K=V/?STEP,Near=0.5/?STEP,
    Next=case Direction of 1 -> floor(K+Near)+1; -1 -> ceil(K-Near)-1 end,
    round(max(0,min(16,Next))*?STEP).

%% Where the Session's volume started, or the last volume key put it.
gossip_topic(<<"volume_step">>) ->
    {volume_step,promise,infinity,fun(V) when is_integer(V),V>=0,V=<100 -> ok end};
gossip_topic(_) -> undefined.
gossip_event({delivered,_}) -> gen_server:cast(swarm_session_scope:ref(?MODULE),changed);
gossip_event(_) -> ok.

init([]) ->
    _=swarm_published_state:open(?MODULE),
    self() ! look,
    {ok,#{sent => none,own => {0,none}}}.
handle_call({start_at,V},_,#{own := Own}=S) ->
    case max(Own,newest()) of
        {_,none} -> {reply,ok,tell(V,S)};
        _ -> {reply,ok,S}
    end;
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
handle_cast(changed,S) -> {noreply,mix(S)};
%% Presses come faster than their records can be read back: the next one
%% continues from this Device's own last, unless a newer record stands.
handle_cast({step,Direction},#{own := Own}=S) ->
    case max(Own,newest()) of
        {_,none} -> {noreply,S};
        {_,V} -> {noreply,tell(stepped(V,Direction),S)}
    end;
handle_cast(_,S) -> {noreply,S}.
%% The engine can start later than the volume was set.
handle_info(look,S) -> erlang:send_after(1000,self(),look),{noreply,mix(S)};
handle_info(_,S) -> {noreply,S}.

tell(V,#{own := Own}=S) ->
    {Before,_}=max(Own,newest()),
    Rev=max(erlang:system_time(millisecond),Before+1),
    ok=swarm_gossip:observe(self,<<"volume_step">>,V,Rev),
    mix(S#{own := {Rev,V}}).

%% Tells the engine and the UI once per change.
mix(#{sent := Sent,own := Own}=S) ->
    {_,V}=max(Own,newest()),
    ok=swarm_published_state:publish(?MODULE,V),
    case swarm_session_scope:whereis(ba_audio_engine) of
        undefined -> S#{sent := none};
        Engine when Sent=:={Engine,V} -> S;
        Engine -> gen_server:cast(Engine,{session_volume,case V of none -> -1.0;_ -> V/100 end}),S#{sent := {Engine,V}}
    end.
