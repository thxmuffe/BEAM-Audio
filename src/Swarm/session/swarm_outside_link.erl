%% One neighbour chosen at random from the whole Session. Neighbours met through
%% introductions all come from one part of it, so a few Devices that start
%% together can fill each other's places and be cut off from the rest without
%% noticing: each has enough neighbours and stops looking (docs/SWARM-COMPARISON.md).
%% A Device with enough neighbours therefore asks Reception once more, a while
%% after its search, and links to one contact it does not have yet. It keeps that
%% link, and looks again only when it is lost or Reception comes back.
%% Runs in the Session owner, on its state.
-module(swarm_outside_link).
-export([initial/0,arm/1,look/2,contacts/3,path_up/2,reply/4,next/2,renew/1,peer/1]).

%% Checking is local; only a Device without its outside link asks Reception.
-define(CHECK_MS,10000).
%% Nobody new to link to: ask less and less often.
-define(CHECK_MAX_MS,320000).
-define(ANSWER_MS,8000).

initial() -> #{peer => undefined,timer => undefined,wait => ?CHECK_MS}.

%% Spread over time, so that Devices that start together do not ask together.
arm(#{outside := #{wait := Wait}=O}=S) ->
    Ref=make_ref(),
    erlang:send_after(Wait div 2+rand:uniform(Wait),self(),{look_outside,Ref}),
    S#{outside := maps:remove(trying,O#{timer := Ref})}.

%% Reception was away: the Session may have been in two parts meanwhile.
renew(#{outside := O}=S) -> arm(S#{outside := O#{peer := undefined,wait := ?CHECK_MS}}).

look(Ref,#{outside := #{timer := Ref,peer := Peer},active := Active,startup := done,target := Target,
           primary := Primary,receptions := Receptions,cap := Cap}=S)
        when not is_map_key(Peer,Active),map_size(Active)>=Target,map_size(Active)<2*Target,
             map_size(Receptions)>0 ->
    [URL|_]=[U || U <- [Primary|maps:keys(Receptions)],is_map_key(U,Receptions)],
    Self=self(),
    swarm_session_scope:spawn(fun() -> Self ! {outside_contacts,Ref,swarm_reception:lookup(URL,Cap)} end),
    S;
look(Ref,#{outside := #{timer := Ref}}=S) -> arm(S);
look(_,S) -> S.

contacts(Ref,Result,#{outside := #{timer := Ref},id := Id,active := Active}=S) ->
    Peers=case Result of {ok,Ps} -> Ps;_ -> [] end,
    New=[P || P <- lists:uniq(Peers),P=/=Id,swarm_hex:valid(P,64),not is_map_key(P,Active)],
    try_next(New,S);
contacts(_,_,S) -> S.

try_next([],#{outside := #{wait := Wait}=O}=S) ->
    arm(S#{outside := O#{wait := min(?CHECK_MAX_MS,2*Wait)}});
try_next([Peer|Rest],#{outside := O}=S) ->
    case swarm_exclusions:neighbour_blocked(Peer) of
        true -> try_next(Rest,S);
        false ->
            Search=swarm_hex:random(16),
            erlang:send_after(?ANSWER_MS,self(),{outside_unanswered,Search}),
            case swarm_direct_path:connected(Peer) of
                true -> swarm_gossip:neighbour(Peer,Search,request);
                false -> [swarm_direct_path:probe(Peer) || not swarm_direct_path:setting_up(Peer)]
            end,
            S#{outside := O#{trying => {Peer,Search,Rest}}}
    end.

path_up(Peer,#{outside := #{trying := {Peer,Search,_}}}=S) ->
    swarm_gossip:neighbour(Peer,Search,request),S;
path_up(_,S) -> S.

reply(Peer,Search,accepted,#{outside := #{trying := {Peer,Search,_}}=O}=S) ->
    {accept,arm(S#{outside := O#{peer := Peer,wait := ?CHECK_MS}})};
reply(Peer,Search,_,#{outside := #{trying := {Peer,Search,_}}}=S) -> {done,next(Search,S)};
reply(_,_,_,_) -> none.

%% The contact is full or did not answer. It may have become a neighbour by itself.
next(Search,#{outside := #{trying := {Peer,Search,Rest}}=O,active := Active,startup := Startup}=S) ->
    case is_map_key(Peer,Active) of
        true -> arm(S#{outside := O#{peer := Peer,wait := ?CHECK_MS}});
        false ->
            %% A search that began meanwhile may be using this path.
            [swarm_direct_path:close(Peer) || Startup=:=done],
            try_next(Rest,S)
    end;
next(_,S) -> S.

%% The outside link while it lasts, for diagnosis.
peer(#{outside := #{peer := Peer},active := Active}) when is_map_key(Peer,Active) -> Peer;
peer(_) -> null.
