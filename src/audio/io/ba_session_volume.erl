%% The Session's volume: where a Device on air last set its volume knob. One
%% for everyone: with several Devices on air the latest change stands, and
%% every stream and calibration's sweeps play at it. Audio is always sent as
%% it is. The knob also travels in each stream's reports, so the engine follows
%% a change at once; the record settles which one stands.
%%
%% Follow volume changes, not levels: a volume key pressed on any Device of the
%% Session (step/1) moves the Session's volume one step from where it stands,
%% never past 0 or 100, even when that Device's own knob is already at its end.
%% The newest record stands, a step or a knob moved on air.
-module(ba_session_volume).
-behaviour(gen_server).
-behaviour(ba_gossip_owners).
-export([start_link/0,current/0,own_knob/1,step/1]).
-export([gossip_topic/1,gossip_event/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
-ifdef(TEST).
-export([heard/4,mark/2,stepped/2]).
-endif.
%% After going on air, time for the others' records to arrive first.
-define(SETTLE_MS,5000).
%% One volume key press, in percent: Apple's 16 steps over the whole range.
-define(STEP,6.25).

start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).

%% {Device that set it, percent}; none before anyone did, or while the Device
%% whose knob set it is off air.
-spec current() -> {binary(),0..100} | none.
current() ->
    case standing() of
        {_,Author,V} -> {Author,V};
        none -> none
    end.

%% A volume key on this Device: Direction 1 up, -1 down.
-spec step(1 | -1) -> ok.
step(Direction) when Direction=:=1;Direction=:=-1 ->
    gen_server:cast(ba_session_scope:ref(?MODULE),{step,Direction}).

%% Where one step from the standing volume goes: the next of the 16 steps up
%% or down, so presses never drift and 16 take full volume to silence. A volume
%% within half a percent of a step counts as on it.
stepped(none,Direction) -> stepped(100,Direction);
stepped(V,Direction) ->
    K=V/?STEP,Near=0.5/?STEP,
    Next=case Direction of 1 -> floor(K+Near)+1; -1 -> ceil(K-Near)-1 end,
    round(max(0,min(16,Next))*?STEP).

%% The newest record that stands: {knob | step, Device, percent} or none. A knob
%% stands while its Device is on air; a step until another record is newer.
standing() ->
    Knobs=[{R,A,knob,V} || #{revision := R,author := A,value := V} <- ba_gossip:records(<<"session_volume">>)],
    Steps=[{R,A,step,V} || #{revision := R,author := A,value := V} <- ba_gossip:records(<<"volume_step">>)],
    case Knobs++Steps of
        [] -> none;
        Records ->
            case lists:max(Records) of
                {_,Author,step,V} -> {step,Author,V};
                {_,Author,knob,V} ->
                    Standing=case ba_session:published_status() of
                        #{id := Author} -> knob()=:=V;
                        _ -> ba_stream_host:broadcast_announced([Author])
                    end,
                    case Standing of true -> {knob,Author,V};false -> none end
            end
    end.

%% Whether Author's volume already turns down what this Device plays: Author
%% broadcasts from the output this Device plays on (a Mac, or the Mac app and its
%% Web UI). Applying the volume as well would count that knob twice. Windows taps
%% a virtual cable, whose knob turns down only the broadcast: there it applies.
%% Until both its knobs are known, this Device is taken to play through its own.
%% A step is no knob: every Device applies it.
own_knob(Author) ->
    case standing() of
        {step,_,_} -> false;
        _ -> knob_shared(Author)
    end.
knob_shared(Author) ->
    Mine=ba_published_state:get(?MODULE,[output],none),
    Tapped=[V || #{author := A,value := V} <- ba_gossip:records(<<"volume_output">>),A=:=Author],
    case ba_session:published_status() of
        #{id := Author} when Mine=:=none;Tapped=:=[] -> true;
        _ -> Mine=/=none andalso lists:member(Mine,Tapped)
    end.

%% An output as the Session sees it: only a Device on the same one can tell which.
mark(_,<<>>) -> none;
mark(Session,Id) -> binary:part(binary:encode_hex(crypto:hash(sha256,[Session,0,Id]),lowercase),0,32).

%% This Device's knob while it is on air, in percent. Only a broadcast's
%% capture names it, not a microphone's.
knob() ->
    case [V || #{volume := V} <- ba_published_state:get(ba_audio_connection_stats,[audio,captures],[]),is_number(V)] of
        [V|_] -> round(100*V);
        [] -> none
    end.

gossip_topic(<<"session_volume">>) ->
    {session_volume,promise,infinity,fun(V) when is_integer(V),V>=0,V=<100 -> ok end};
%% Where the last volume key pressed in the Session put the volume.
gossip_topic(<<"volume_step">>) ->
    {volume_step,promise,infinity,fun(V) when is_integer(V),V>=0,V=<100 -> ok end};
%% The output whose knob the author reports while on air.
gossip_topic(<<"volume_output">>) ->
    {volume_output,promise,infinity,fun(V) when is_binary(V),byte_size(V)=:=32 -> ok end};
gossip_topic(_) -> undefined.
gossip_event({delivered,_}) -> gen_server:cast(ba_session_scope:ref(?MODULE),changed);
gossip_event(_) -> ok.

init([]) ->
    _=ba_published_state:open(?MODULE),
    self() ! look,
    {ok,#{knob => off_air,sent => none,tapped => none}}.
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
handle_cast(changed,S) -> {noreply,mix(S)};
handle_cast({step,Direction},S) ->
    V=stepped(case current() of none -> none;{_,Now} -> Now end,Direction),
    ok=ba_gossip:promise(<<"volume_step">>,V),
    {noreply,mix(S)};
handle_cast({knobs,#{output := Output,tapped := Tapped}},#{tapped := Was}=S) ->
    case ba_session:published_status() of
        #{session := Session} ->
            ok=ba_published_state:publish(?MODULE,#{output => mark(Session,Output)}),
            Now=case mark(Session,Tapped) of none -> Was;Mark -> Mark end,
            [ba_gossip:promise(<<"volume_output">>,Now) || Now=/=Was],
            {noreply,mix(S#{tapped := Now})};
        _ -> {noreply,S}
    end;
handle_cast(_,S) -> {noreply,S}.
%% The engine's readings are published about once a second, without a message.
handle_info(look,#{knob := Was}=S) ->
    erlang:send_after(1000,self(),look),
    Knob=knob(),
    {Say,Next}=heard(Knob,erlang:monotonic_time(millisecond),fun() -> current()=/=none end,Was),
    [ba_gossip:promise(<<"session_volume">>,Knob) || Say],
    {noreply,mix(S#{knob := Next})};
handle_info(_,S) -> {noreply,S}.

%% Whether to tell the Session this knob: when it moves on air, and otherwise
%% only while no Device on air has set the volume. State: off_air, or since
%% when on air and the knob last seen.
heard(none,_,_,_) -> {false,off_air};
heard(Knob,Now,_,off_air) -> {false,{Now,Knob}};
heard(Knob,_,_,{Since,Seen}) when Knob=/=Seen -> {true,{Since,Knob}};
heard(_,Now,_,{Since,_}=S) when Now-Since<?SETTLE_MS -> {false,S};
heard(_,_,Standing,S) -> {not Standing(),S}.

%% Tells the engine once per change.
mix(#{sent := Sent}=S) ->
    V=case current() of
        none -> {-1.0,false};
        {Author,Percent} -> case own_knob(Author) of true -> {1.0,true};false -> {Percent/100,false} end
    end,
    case ba_session_scope:whereis(ba_audio_engine) of
        undefined -> S#{sent := none};
        Engine when Sent=:={Engine,V} -> S;
        Engine -> {Volume,Own}=V,gen_server:cast(Engine,{session_volume,Volume,Own}),S#{sent := {Engine,V}}
    end.
