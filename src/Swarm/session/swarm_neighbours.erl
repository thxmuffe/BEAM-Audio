%% Neighbour discovery, admission, presence and repair. These transitions
%% run in the Session owner, which saves and publishes the resulting view.
-module(swarm_neighbours).
-export([default_target/0,target/0,initial/0,info/2,introduction/3,callback/4,neighbour/4,refresh/1,encounter/2,forget/2,
         discovery_status/1,search_status/1,known/1,contacts/1]).

-ifdef(TEST).
-export([queue_order/3,initial_groups/1,allows_callback/4]).
-endif.

-define(SEARCH_MS,20000).
%% Initial branch quotas and subsequent individual probes share this window.
-define(CONTACT_MS,1000).
-define(RETRY_REQUEST_MS,1000).
-define(CONTACTS,8).
%% A Device below its target retries with bounded backoff; one with no
%% neighbour searches again at once (one more Reception call) while there are
%% other Devices.
-define(RETRY_MIN_MS,5000).
-define(RETRY_MAX_MS,60000).
%% Devices this one has dealt with, most recent first.
-define(ENCOUNTERED,64).
%% A contact that did not connect during a search is tried last by the next
%% searches for ten minutes, so that live contacts are not kept waiting behind
%% Devices that have left. Reception can still name departed Devices.
-define(FAILED_MS,600000).
-define(FAILED_MAX,256).

default_target() -> 7.

target() -> min(?CONTACTS,max(1,swarm_settings:app(neighbour_target,default_target()))).

initial() ->
    #{encountered => [],contacts => [],failed => #{},active => #{},present => [],receptions => #{},
      startup => waiting,searched => false,retry_ms => ?RETRY_MIN_MS,retry => undefined,
      target => target()}.

%% The signed author is a Reception address in this Session. The response
%% goes to that Device, independently of the gossip hops that found us.
introduction(Peer,Search,#{active := Active}=S) ->
    [swarm_direct_path:callback(Peer,Search) || not is_map_key(Peer,Active),available(Peer,S)],
    S.

callback(Peer,Search,Value,#{startup := #{until := Until}=Start,active := Active}=S) ->
    Now=now_ms(),
    case Now<Until andalso not is_map_key(Peer,Active) andalso
            allows_callback(Peer,Search,Start,Now) andalso not swarm_exclusions:blocked(Peer) of
        true ->
            swarm_direct_path:setup(Peer,Value,reception),
            Next=add_candidate(Peer,S,Start,Search),
            case swarm_direct_path:connected(Peer) of true -> ready(Peer,Next); false -> Next end;
        false -> S
    end;
callback(_,_,_,S) -> S.

info(path_ready,#{startup := waiting}=S) -> {noreply,search(S)};
info(path_ready,S) ->
    %% A transport worker restart lost every path and invalidated the search.
    {noreply,search(refresh(S#{active := #{}}))};
info({reception_event,URL,connected},#{receptions := Receptions}=S) ->
    %% After an outage nothing is known to have failed.
    Next=S#{receptions := Receptions#{URL => true},failed => #{}},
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
        Peer <- maps:keys(Requested),swarm_direct_path:connected(Peer)],
    Next=advance(offer_neighbours(S)),
    [schedule_tick(Search) || is_map(maps:get(startup,Next))],
    {noreply,Next};
info({path_up,Peer,_},S) -> {noreply,refresh(path_up(Peer,S))};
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
info({path_down,Peer},#{active := Active}=S) ->
    Next=refresh(release_request(Peer,S#{active := maps:remove(Peer,Active)})),
    {noreply,case Next of
        #{startup := #{contact := {Peer,_,_}}=Start} -> advance(offer_neighbours(Next#{startup := Start#{contact := undefined}}));
        #{startup := done,target := Target} when is_map_key(Peer,Active),map_size(Active)-1<Target -> search(Next);
        _ -> offer_neighbours(Next)
    end};
info(_,S) -> {noreply,S}.

%% One admission ID per search. Initial introductions can have separate IDs.
%% Progress extends sequential probes only. The initial split has a fixed deadline.
search(S) ->
    Join=swarm_hex:random(16),Now=now_ms(),
    Start=#{join => Join,until => Now+?SEARCH_MS,contact => undefined,queue => [],
            lookup => undefined,asked => [],tried => [],peers => #{},ready => [],requested => #{}},
    schedule_tick(Join),
    advance(S#{startup := Start,retry := undefined}).

schedule_tick(Join) -> erlang:send_after(?RETRY_REQUEST_MS,self(),{search_tick,Join}).

advance(#{startup := #{until := Until}=Start,active := Active,target := Target}=S) ->
    Now=now_ms(),
    case Now>=Until orelse map_size(Active)>=Target of
        true -> finish_startup(S);
        false -> next_contact(maps:get(contact,Start),Now,S)
    end;
advance(S) -> S.

next_contact({_,Until,_},Now,S) when Now<Until -> S;
next_contact({_,_,split},Now,#{startup := #{join := Join,queue := [],tried := Roots}=Start}=S) ->
    %% No spare Reception contact. Ask one live root again without quotas.
    case [P || P <- Roots,swarm_direct_path:connected(P)] of
        [Peer|_] -> swarm_gossip:introduce(Peer,Join),
                    S#{startup := Start#{contact := {Peer,Now+?CONTACT_MS,collecting}}};
        [] -> select_contact(Now,S#{startup := Start#{contact := undefined}})
    end;
next_contact(_,Now,#{startup := Start}=S) ->
    select_contact(Now,S#{startup := Start#{contact := undefined}}).

%% When the search ends, close the attempts that never became neighbours or
%% candidates. A contact may independently have become an accepted neighbour
%% or sent a callback while we were probing it. Keep those paths.
close_unused_probes(#{startup := #{tried := Tried,peers := Peers},active := Active}) ->
    [swarm_direct_path:close(Peer) || Peer <- Tried,not is_map_key(Peer,Active),not is_map_key(Peer,Peers)],ok;
close_unused_probes(_) -> ok.

select_contact(Now,#{startup := #{queue := [Peer|Rest],tried := Tried}=Start,active := Active}=S) ->
    Next=S#{startup := Start#{queue := Rest}},
    case maps:is_key(Peer,Active) orelse swarm_exclusions:blocked(Peer) of
        true -> select_contact(Now,Next);
        false ->
            Probing=Next#{startup := Start#{queue := Rest,tried := add_once(Peer,Tried),contact := {Peer,Now+?CONTACT_MS,probing}}},
            probe(Peer,Probing)
    end;
%% One Reception call per search names up to eight contacts; the joining
%% load is then carried by Devices, not Reception. Out of contacts, try the
%% same ones again, one a second, until the target is reached.
select_contact(_,#{startup := #{lookup := undefined,asked := []}}=S) -> lookup_contacts(S);
select_contact(Now,#{startup := #{lookup := undefined,named := [_|_]=Named}=Start,active := Active}=S) ->
    case [P || P <- Named,not is_map_key(P,Active),not swarm_exclusions:blocked(P)] of
        [] -> S;
        Again -> select_contact(Now,S#{startup := Start#{queue := Again}})
    end;
select_contact(_,S) -> S.

lookup_contacts(#{startup := #{join := Join,asked := Asked}=Start,cap := Cap,
                  primary := Primary,receptions := Receptions}=S) ->
    URLs=[Primary|lists:delete(Primary,maps:keys(Receptions))],
    case [U || U <- URLs,is_map_key(U,Receptions),not lists:member(U,Asked)] of
        [URL|_] ->
            Self=self(),
            swarm_session_scope:spawn(fun() -> Self ! {search_contacts,Join,URL,swarm_reception:lookup(URL,Cap)} end),
            S#{startup := Start#{lookup := URL,asked := [URL|Asked]}};
        [] -> S
    end.

contact_list({ok,Owners},#{id := Id,contacts := Contacts,active := Active,startup := #{tried := Tried}=Start}=S) ->
    Candidates=[P || P <- Owners,P=/=Id,swarm_hex:valid(P,64),not swarm_exclusions:blocked(P)],
    Failed=maps:get(failed,S,#{}),Now=now_ms(),
    Fresh=[P || P <- Candidates,not is_map_key(P,Active),not lists:member(P,Tried)],
    Queue=queue_order(lists:uniq(Fresh),Failed,Now),
    Next=S#{contacts := lists:sublist(Candidates++(Contacts--Candidates),?CONTACTS),
            startup := Start#{queue := Queue,named => lists:sublist(Candidates,?CONTACTS)}},
    start_contacts(swarm_session:publish(Next),Now);
contact_list(_,S) -> advance(S).

%% Only diversify the first join at the default target. Reserve one place
%% per root and take the first 2, 1 and 1 distinct callbacks respectively.
initial_groups(#{searched := false,target := 7,active := Active,
                 startup := #{tried := [],queue := [A,B,C|Rest]}}) when map_size(Active)=:=0 ->
    {[A,B,C],Rest,#{A => {swarm_hex:random(16),2},B => {swarm_hex:random(16),1},C => {swarm_hex:random(16),1}}};
initial_groups(_) -> none.

start_contacts(#{startup := #{until := Until}=Start}=S,Now) when Now<Until ->
    case initial_groups(S) of
        none -> advance(S);
        {Roots,Rest,Groups} ->
            Deadline=Now+?CONTACT_MS,
            Split=Start#{queue := Rest,tried := Roots,groups => Groups,
                         contact := {undefined,Deadline,split}},
            lists:foldl(fun probe/2,S#{startup := Split},Roots)
    end;
start_contacts(S,_) -> advance(S).

probe(Peer,S) ->
    case swarm_direct_path:connected(Peer) of
        true -> path_up(Peer,S);
        false ->
            [swarm_direct_path:probe(Peer,reception) || not swarm_direct_path:setting_up(Peer)],
            S
    end.

%% After one ordinary contact interval any branch can fill vacancies.
allows_callback(Peer,Search,#{join := Join,peers := Peers}=Start,Now) ->
    Groups=maps:get(groups,Start,#{}),
    case maps:get(contact,Start,undefined) of
        {_,Deadline,split} when Now<Deadline ->
            not is_map_key(Peer,Groups) andalso
            lists:any(fun({Id,Limit}) ->
                Id=:=Search andalso (is_map_key(Peer,Peers) orelse
                    length([ok || Branch <- maps:values(Peers),Branch=:=Id])<Limit)
            end,maps:values(Groups));
        _ ->
            (Search=:=Join orelse lists:keymember(Search,1,maps:values(Groups))) andalso
                (is_map_key(Peer,Peers) orelse map_size(Peers)<?CONTACTS)
    end.

path_up(Peer,#{startup := #{join := Join,until := Until,contact := {Peer,_,probing}}=Start}=S) ->
    Now=now_ms(),
    case Now<Until of
        true ->
            swarm_gossip:introduce(Peer,Join),
            ready(Peer,add_candidate(Peer,S,Start#{contact := {Peer,Now+?CONTACT_MS,collecting}}));
        false -> finish_startup(S)
    end;
path_up(Peer,#{startup := #{peers := Peers}}=S) when is_map_key(Peer,Peers) ->
    ready(Peer,S);
path_up(Peer,#{startup := #{join := Join,until := Until,tried := Tried}=Start}=S) ->
    case now_ms()<Until andalso lists:member(Peer,Tried) of
        true ->
            {Id,_}=maps:get(Peer,maps:get(groups,Start,#{}),{Join,0}),
            swarm_gossip:introduce(Peer,Id),
            ready(Peer,add_candidate(Peer,S,Start));
        false -> S
    end;
path_up(_,S) -> S.

add_candidate(Peer,S,Start) -> add_candidate(Peer,S,Start,true).
add_candidate(Peer,S,#{peers := Peers}=Start,_) when is_map_key(Peer,Peers) ->
    S#{startup := Start};
add_candidate(Peer,S,#{peers := Peers}=Start,Branch) ->
    S#{startup := extend_contact(Start#{peers := Peers#{Peer => Branch}})}.

extend_contact(#{contact := {Peer,_,collecting}}=Start) -> Start#{contact := {Peer,now_ms()+?CONTACT_MS,collecting}};
extend_contact(Start) -> Start.

ready(Peer,#{startup := #{ready := Ready}=Start}=S) ->
    offer_neighbours(S#{startup := Start#{ready := add_once(Peer,Ready)}}).

offer_neighbours(#{startup := #{join := Join,ready := Ready,requested := Requested,until := Until}=Start,
                   target := Target,active := Active}=S) ->
    Slots = Target-map_size(Active)-map_size(Requested),
    case now_ms()<Until andalso Slots>0 of
        true ->
            Peers = lists:sublist([P || P <- Ready,not maps:is_key(P,Active),not maps:is_key(P,Requested),
                                       swarm_direct_path:connected(P)],Slots),
            [swarm_gossip:neighbour(P,Join,request) || P <- Peers],
            S#{startup := Start#{ready := Ready--Peers,requested := maps:merge(Requested,maps:from_keys(Peers,true))}};
        false -> S
    end;
offer_neighbours(S) -> S.

%% An outbound request reserves a slot until it is answered or the startup
%% expires. A simultaneous request from the same Device shares that slot.
-spec neighbour(binary(),binary(),swarm_gossip_record:decision(),map()) -> map().
neighbour(Peer,Join,request,S) ->
    case swarm_direct_path:connected(Peer) of
        true ->
            case available(Peer,S) of
                true -> swarm_gossip:neighbour(Peer,Join,accepted),accept_neighbour(Peer,S);
                false -> swarm_gossip:neighbour(Peer,Join,full),S
            end;
        false -> S
    end;
neighbour(Peer,Join,Decision,#{startup := #{join := Join,requested := Requested,until := Until}}=S)
        when is_map_key(Peer,Requested) ->
    case now_ms()<Until andalso Decision=:= accepted andalso swarm_direct_path:connected(Peer) of
        true -> accept_neighbour(Peer,S);
        false -> offer_neighbours(release_request(Peer,S))
    end;
neighbour(_,_,_,S) -> S.

available(Peer,#{active := Active,target := Target,startup := Start}) ->
    Requested = case Start of #{requested := R} -> R;_ -> #{} end,
    %% Both ends count an edge. Never more than twice the target; leave room for arrivals after this Device
    %% finishes its own search, or a full small mesh cannot grow.
    not swarm_exclusions:blocked(Peer) andalso
        (maps:is_key(Peer,Active) orelse maps:is_key(Peer,Requested) orelse
         map_size(Active)+map_size(Requested)<2*Target).

accept_neighbour(Peer,#{active := Active,target := Target,session := Session}=S) ->
    case maps:is_key(Peer,Active) of
        true -> S;
        false ->
            swarm_direct_path:activate(Peer),
            swarm_sessions:remember_peer(Session,Peer),
            Next = release_request(Peer,encounter(Peer,S#{active := Active#{Peer => true},retry_ms := ?RETRY_MIN_MS})),
            Ready = refresh(progress(Next)),
            case map_size(Active)+1>=Target of
                true -> finish_startup(Ready);
                false -> offer_neighbours(Ready)
            end
    end.

progress(#{startup := Start}=S) when is_map(Start) -> S#{startup := extend_contact(Start)};
progress(S) -> S.

release_request(Peer,#{startup := #{requested := Requested,ready := Ready}=Start}=S) ->
    S#{startup := Start#{requested := maps:remove(Peer,Requested),ready := lists:delete(Peer,Ready)}};
release_request(_,S) -> S.

finish_startup(#{startup := #{tried := Tried},active := Active,contacts := Contacts,target := Target,retry_ms := Delay}=S0) ->
    close_unused_probes(S0),
    S=remember_failed(S0),
    Summary=#{contacts => length(Contacts),attempts => length(Tried),
              connected_contacts => length([P || P <- Tried,swarm_direct_path:connected(P)]),
              accepted => map_size(Active)},
    Done=S#{startup := done,startup_result => Summary,searched := true},
    case map_size(Active)<Target of
        true when map_size(Active)=:=0,Tried=/=[] ->
            %% Alone, though other Devices exist: search again at once.
            Ref=make_ref(),
            self() ! {search_again,Ref},
            Done#{retry := Ref};
        true ->
            Ref=make_ref(),
            erlang:send_after(Delay,self(),{search_again,Ref}),
            Done#{retry := Ref,retry_ms := min(?RETRY_MAX_MS,2*Delay)};
        false -> Done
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
    Base=#{target => Target,accepted => map_size(Active)},
    case Startup of
        #{join := Join,tried := Tried,requested := Requested} ->
            Base#{phase => searching,search_id => Join,contacts_tried => Tried,
                  requests_pending => maps:keys(Requested)};
        waiting -> Base#{phase => waiting};
        done -> Base#{phase => case is_reference(maps:get(retry,S,undefined)) of
            true -> backoff;false -> idle end}
    end.

%% The contacts of this search that never became a neighbour or candidate.
remember_failed(#{startup := #{tried := Tried,peers := Peers},active := Active}=S) ->
    Now=now_ms(),
    Old=maps:filter(fun(_,Until) -> Until>Now end,maps:get(failed,S,#{})),
    New=lists:foldl(fun(Peer,Acc) -> Acc#{Peer => Now+?FAILED_MS} end,Old,
        [Peer || Peer <- Tried,not is_map_key(Peer,Active),not is_map_key(Peer,Peers),not swarm_direct_path:connected(Peer)]),
    S#{failed => case map_size(New)>?FAILED_MAX of
        true -> maps:from_list(lists:sublist(lists:reverse(lists:keysort(2,maps:to_list(New))),?FAILED_MAX));
        false -> New
    end};
remember_failed(S) -> S.

%% Contacts that failed recently go last, in the order Reception named them.
queue_order(Peers,Failed,Now) ->
    {Bad,Good}=lists:partition(fun(P) -> maps:get(P,Failed,0)>Now end,Peers),
    Good++Bad.

add_once(Peer,Peers) ->
    case lists:member(Peer,Peers) of true -> Peers;false -> Peers++[Peer] end.
encounter(Peer,#{encountered := Seen}=S) ->
    S#{encountered := lists:sublist([Peer|lists:delete(Peer,Seen)],?ENCOUNTERED)}.

refresh(#{state := authorized,active := Active,present := Previous}=S) ->
    %% Departure closes the path. No presence record is retained.
    Present = lists:sort([Peer || Peer <- maps:keys(Active),swarm_direct_path:connected(Peer)]),
    case Present=:=Previous of
        true -> S;
        false ->
            swarm_join_history:changed(maps:get(session,S),length(Present)),
            swarm_session:publish(S#{present := Present})
    end;
refresh(S) -> S.

%% Forget locally. Closing the path lets repair look for neighbours again.
forget(Peer,#{encountered := Seen,session := Session}=S) ->
    swarm_sessions:forget_peer(Session,Peer),
    swarm_direct_path:close(Peer),
    swarm_session:publish(S#{encountered := lists:delete(Peer,Seen)}).

%% ---- Neighbours --------------------------------------------------------------------------
%% Dark Sessions: the Devices shown are this one and the ones it has bumped
%% into. There is no Manager; nobody knows the rest.
known(#{id := Id}=S) -> [Id|lists:delete(Id,maps:get(encountered,S))].
contacts(#{id := Id,encountered := Seen,contacts := Contacts}) ->
    lists:delete(Id,lists:usort(Seen++Contacts)).
now_ms() -> erlang:monotonic_time(millisecond).
