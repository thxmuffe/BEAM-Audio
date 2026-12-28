%% The last ?KEEP calibration values of each speaker this Device played on, newest
%% first, in its own settings (speaker_history in user.device.config). They stay
%% when a Session is forgotten.
%%
%% A value is relative to the Devices of its round. Two speakers measured in the
%% same round compare without them: this Device's own speaker is the reference
%% for what a separate one adds.
-module(ba_speaker_history).
-export([add/4,measured/2,values/1,shared_id/1]).
-define(KEEP,10).

%% A round reports again as more is heard: its latest word replaces the earlier.
add([],_,_,_) -> ok;
add(Speakers,Session,Round,At) ->
    _=swarm_settings:update(speaker_history,fun(All) ->
        lists:foldl(fun({Id,Name,Ms},Acc) ->
            Earlier=[V || #{round := R}=V <- maps:get(values,maps:get(Id,Acc,#{}),[]),R=/=Round],
            Acc#{Id => #{name => Name,values => lists:sublist([#{at => At,ms => Ms,round => Round,session => Session}|Earlier],?KEEP)}}
        end,All,Speakers)
    end,#{}),ok.

values(Id) -> maps:get(values,maps:get(Id,swarm_settings:get(speaker_history,#{}),#{}),[]).

%% Its latest value in this Session, applied or not.
measured(Id,Session) ->
    case [Ms || #{ms := Ms,session := In} <- values(Id),In=:=Session] of [Ms|_] -> Ms;[] -> null end.

%% The same for one Bluetooth speaker on every Device whose OS puts the speaker's
%% address first in its ID, as macOS and iOS do; null for others. The address
%% itself is not told to anyone.
shared_id(Id) when is_binary(Id) ->
    case re:run(Id,"^(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}(?![0-9A-Fa-f])",[{capture,first,binary}]) of
        {match,[Address]} ->
            Plain=string:uppercase(binary:replace(Address,[<<":">>,<<"-">>],<<>>,[global])),
            binary:encode_hex(binary:part(crypto:hash(sha256,["beamaudio speaker ",Plain]),0,8));
        nomatch -> null
    end;
shared_id(_) -> null.
