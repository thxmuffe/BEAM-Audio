%% Neighbour discovery, admission, presence and repair. These transitions
%% run in the Session owner, which saves and publishes the resulting view.
-module(swarm_neighbours).
-export([default_target/0,target/0,initial/0,info/2,introduction/3,callback/4,neighbour/4,refresh/1,encounter/2,forget/2,
         discovery_status/1,search_status/1,known/1,contacts/1]).

-define(POLICY,swarm_neighbour_policy).
-define(RETRY_REQUEST_MS,1000).
-define(ENCOUNTERED,64).

default_target() -> 7.

%% A job's members are all each other's neighbours, whatever the Session's
%% setting: what one says reaches every other.
target() ->
    ?POLICY:target(case swarm_jobs:contacts() of
        {ok,_} -> swarm_jobs:max_devices();
        none -> swarm_settings:app(neighbour_target,default_target())
    end).

initial() ->
    (?POLICY:initial(target()))#{outside => swarm_outside_link:initial()}.

%% The signed author is a Reception address in this Session. The response
%% goes to that Device, independently of the gossip hops that found us.
introduction(Peer,Search,#{active := Active}=S) ->
    [swarm_direct_path:callback(Peer,Search) || not is_map_key(Peer,Active),incoming(Peer,S)],
    S.

callback(Peer,Search,Value,#{startup := #{until := Until}=Start,active := Active}=S) ->
    Now=now_ms(),
    case Now<Until andalso not is_map_key(Peer,Active) andalso
            ?POLICY:allows_callback(Peer,Search,Start,Now) andalso not swarm_exclusions:neighbour_blocked(Peer) of
        true ->
            swarm_direct_path:setup(Peer,Value),
            Next=?POLICY:candidate(Peer,Search,now_ms(),S),
            case swarm_direct_path:connected(Peer) of true -> ready(Peer,Next); false -> Next end;
        false -> S
    end;
callback(_,_,_,S) -> S.

info({timeout,Ref,exchange_spares},#{spare_timer := Ref,state := authorized}=S) ->
    {noreply,swarm_spares:tick(S)};
info(path_ready,#{startup := waiting}=S) -> {noreply,search(swarm_outside_link:arm(S))};
info(path_ready,S) ->
    %% A transport worker restart lost every path and invalidated the search.
    {noreply,search(refresh(S#{active := #{}}))};
info({reception_event,URL,connected},#{receptions := Receptions}=S) ->
    %% After an outage nothing is known to have failed.
    Back=S#{receptions := Receptions#{URL => true},failed => #{}},
    Next=case S of
        #{searched := true} when map_size(Receptions)=:=0 -> swarm_outside_link:renew(Back);
        _ -> Back
    end,
    {noreply,case Next of
        #{startup := done,active := Active,target := Target} when map_size(Active)<Target -> search(Next);
        _ -> advance(Next)
    end};
info({reception_event,URL,disconnected},#{receptions := Receptions}=S) ->
    {noreply,S#{receptions := maps:remove(URL,Receptions)}};
info({search_again,Ref},#{retry := Ref,startup := done,active := Active,target := Target}=S)
        when map_size(Active)<Target ->
    {noreply,search(S)};
info({search_contacts,Search,URL,Result},#{startup := #{join := Search,lookup := URL}=Start}=S) ->
    {noreply,contact_list(Result,S#{startup := Start#{lookup := undefined}})};
info({search_tick,Search},#{startup := #{join := Search,requested := Requested,until := Until}}=S) ->
    [swarm_gossip:neighbour(Peer,Search,request) || now_ms()<Until,
        Peer <- maps:keys(Requested),usable(Peer)],
    Next=advance(offer_neighbours(S)),
    [schedule_tick(Search) || is_map(maps:get(startup,Next))],
    {noreply,Next};
info({look_outside,Ref},S) -> {noreply,swarm_outside_link:look(Ref,S)};
info({outside_contacts,Ref,Result},S) -> {noreply,swarm_outside_link:contacts(Ref,Result,S)};
info({outside_unanswered,Search},S) -> {noreply,swarm_outside_link:next(Search,S)};
info({path_up,Peer},S) ->
    case swarm_exclusions:neighbour_blocked(Peer) of
        true -> swarm_direct_path:close(Peer),{noreply,S};
        false -> {noreply,refresh(path_up(Peer,swarm_outside_link:path_up(Peer,S)))}
    end;
%% This path was already accepted before its ICE restart. It counts again
%% only now that transport works; replacements may have filled the capacity.
info({path_restored,Peer},S) ->
    case available(Peer,S) of
        true -> {noreply,refresh(accept_neighbour(Peer,S))};
        false -> swarm_direct_path:close(Peer),{noreply,S}
    end;
info({departed,Peer},S) ->
    swarm_direct_path:close(Peer),
    info({path_down,Peer},S);
info({path_down,Peer},S) ->
    {Released,Action}=?POLICY:path_down(Peer,swarm_recommendations:forget(Peer,S)),
    Next=refresh(Released),
    {noreply,case Action of
        advance -> advance(offer_neighbours(Next));
        search -> search(Next);
        offer -> offer_neighbours(Next)
    end};
info(_,S) -> {noreply,S}.

search(S) ->
    Join=swarm_hex:random(16),
    Now=now_ms(),
    Next=swarm_spares:prepare(Now,?POLICY:start(Join,Now,S)),
    schedule_tick(Join),
    advance(Next).

schedule_tick(Join) -> erlang:send_after(?RETRY_REQUEST_MS,self(),{search_tick,Join}).

advance(S) ->
    case ?POLICY:advance(now_ms(),fun swarm_exclusions:neighbour_blocked/1,fun swarm_direct_path:connected/1,S) of
        {Next,wait} -> Next;
        {Next,finish} -> finish_startup(Next);
        {Next,{probe,Peer}} -> probe(Peer,swarm_spares:probe(Peer,swarm_spares:remove(Peer,Next)));
        {Next,{introduce,Peer,Join}} -> swarm_gossip:introduce(Peer,Join),Next;
        {#{startup := #{join := Join},cap := Cap}=Next,{lookup,URL}} ->
            Self=self(),
            swarm_scope:spawn(fun() -> Self ! {search_contacts,Join,URL,
                %% A job Session was told whom to contact (swarm_jobs).
                case swarm_jobs:contacts() of none -> swarm_reception:lookup(URL,Cap);Told -> Told end} end),
            Next
    end.

contact_list({ok,Owners},#{id := Id}=S) ->
    Candidates=[P || P <- Owners,P=/=Id,swarm_hex:valid(P,64),not swarm_exclusions:neighbour_blocked(P)],
    Now=now_ms(),
    Listed=?POLICY:contacts(Candidates,Now,S),
    Next=swarm_membership:publish(swarm_neighbourhoods:formation(Now,Listed)),
    case ?POLICY:initial_groups(Now,Next) of
        {Roots,Rest} ->
            Branches=[{P,{swarm_hex:random(16),Limit}} || {P,Limit} <- Roots],
            Split=?POLICY:split({Branches,Rest},Now,Next),
            lists:foldl(fun({Peer,_},Acc) -> probe(Peer,Acc) end,Split,Roots);
        _ -> advance(Next)
    end;
contact_list(_,S) -> advance(S).

probe(Peer,S) ->
    case swarm_direct_path:connected(Peer) of
        true -> path_up(Peer,S);
        false ->
            [swarm_direct_path:probe(Peer) || not swarm_direct_path:setting_up(Peer)],
            S
    end.

path_up(Peer,S) ->
    case ?POLICY:path_up(Peer,now_ms(),S) of
        {Next,wait} -> Next;
        {Next,finish} -> finish_startup(Next);
        {Next,ready} -> ready(Peer,Next);
        {Next,{introduce,Id}} -> swarm_gossip:introduce(Peer,Id),ready(Peer,Next)
    end.

ready(Peer,S) -> offer_neighbours(?POLICY:ready(Peer,S)).

offer_neighbours(#{startup := #{join := Join}}=S) ->
    {Next,Peers}=?POLICY:offer(now_ms(),fun usable/1,S),
    [swarm_gossip:neighbour(P,Join,request) || P <- Peers],
    Next;
offer_neighbours(S) -> S.

%% An outbound request reserves a slot until it is answered or the startup
%% expires. A simultaneous request from the same Device shares that slot.
-spec neighbour(binary(),binary(),swarm_gossip_record:decision(),map()) -> map().
neighbour(Peer,Join,request,S) ->
    case swarm_direct_path:connected(Peer) of
        true ->
            case incoming(Peer,S) of
                true -> swarm_gossip:neighbour(Peer,Join,accepted),accept_neighbour(Peer,S);
                false -> swarm_gossip:neighbour(Peer,Join,full),S
            end;
        false -> S
    end;
neighbour(Peer,Join,Decision,S) ->
    case swarm_outside_link:reply(Peer,Join,Decision,S) of
        {accept,Next} ->
            case swarm_direct_path:connected(Peer) andalso available(Peer,Next) of
                true -> accept_neighbour(Peer,Next);
                false -> swarm_direct_path:close(Peer),Next
            end;
        {done,Next} -> Next;
        none ->
            admission(Peer,?POLICY:reply(Peer,Join,Decision,now_ms(),fun usable/1,S))
    end.

%% Honour existing and crossed requests. Restoration uses available/2 directly.
incoming(Peer,#{active := Active,startup := Start}=S) ->
    Reserved=case Start of #{requested := R} -> is_map_key(Peer,R);_ -> false end,
    available(Peer,S) andalso (is_map_key(Peer,Active) orelse Reserved orelse not swarm_load:busy()).

usable(Peer) -> swarm_direct_path:connected(Peer) andalso not swarm_exclusions:neighbour_blocked(Peer).

available(Peer,S) ->
    not swarm_exclusions:neighbour_blocked(Peer) andalso ?POLICY:available(Peer,S).

accept_neighbour(Peer,S) ->
    admission(Peer,?POLICY:admit(Peer,now_ms(),S)).

admission(_,{S,wait}) -> S;
admission(_,{S,offer}) -> offer_neighbours(S);
admission(Peer,{#{session := Session}=S,{activate,Action}}) ->
    swarm_direct_path:activate(Peer),
    swarm_tabs:remember_peer(Session,Peer),
    Ready=refresh(encounter(Peer,swarm_spares:admitted(Peer,swarm_spares:remove(Peer,S)))),
    case Action of
        finish -> finish_startup(Ready);
        offer -> offer_neighbours(Ready)
    end.

finish_startup(#{startup := #{tried := Tried}}=S) ->
    [swarm_direct_path:close(P) || P <- ?POLICY:unused(S)],
    Connected=[P || P <- Tried,swarm_direct_path:connected(P)],
    case ?POLICY:finish(now_ms(),Connected,S) of
        {Done,stop} -> Done;
        {Done,{retry,Delay}} ->
            Ref=make_ref(),
            case Delay of
                0 -> self() ! {search_again,Ref};
                _ -> erlang:send_after(Delay,self(),{search_again,Ref})
            end,
            Done#{retry := Ref}
    end;
finish_startup(S) -> S.

%% "searching" only until the first search ends; later searches keep the
%% result shown.
discovery_status(#{active := Active}) when map_size(Active)>0 -> connected;
discovery_status(#{searched := true}) -> no_neighbours;
discovery_status(_) -> searching.

%% Connection count and the current search are different observations.
%% Expose the owner's real phase; "connected" alone never means search ended.
search_status(#{active := Active,target := Target,startup := Startup}=S) ->
    Counts=#{target => Target,accepted => map_size(Active),outside => swarm_outside_link:peer(S)},
    Base=case S of
        #{spares := Spare} -> Counts#{spares => length(Spare)};
        _ -> Counts
    end,
    case Startup of
        #{join := Join,tried := Tried,requested := Requested} ->
            Base#{phase => searching,search_id => Join,contacts_tried => Tried,
                  requests_pending => maps:keys(Requested)};
        waiting -> Base#{phase => waiting};
        done -> Base#{phase => case is_reference(maps:get(retry,S,undefined)) of
            true -> backoff;false -> idle end}
    end.

encounter(Peer,#{encountered := Seen}=S) ->
    S#{encountered := lists:sublist([Peer|lists:delete(Peer,Seen)],?ENCOUNTERED)}.

refresh(#{state := authorized,present := Previous}=S) ->
    %% Departure closes the path. No presence record is retained.
    Present = ?POLICY:present(fun swarm_direct_path:connected/1,S),
    case Present=:=Previous of
        true -> S;
        false ->
            swarm_join_history:changed(maps:get(session,S),length(Present)),
            swarm_membership:publish(S#{present := Present})
    end;
refresh(S) -> S.

%% Forget locally. Closing the path lets repair look for neighbours again.
forget(Peer,#{encountered := Seen,session := Session}=S) ->
    swarm_tabs:forget_peer(Session,Peer),
    swarm_direct_path:close(Peer),
    swarm_membership:publish(swarm_spares:remove(Peer,S#{encountered := lists:delete(Peer,Seen)})).

%% ---- Neighbours --------------------------------------------------------------------------
%% Dark Sessions: the Devices shown are this one and the ones it has bumped
%% into. There is no Manager; nobody knows the rest.
known(#{id := Id}=S) -> [Id|lists:delete(Id,maps:get(encountered,S))].
contacts(#{id := Id,encountered := Seen,contacts := Contacts}) ->
    lists:delete(Id,lists:usort(Seen++Contacts)).
now_ms() -> erlang:monotonic_time(millisecond).
