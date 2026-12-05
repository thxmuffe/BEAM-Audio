%% Neighbour discovery, admission, presence and repair. These transitions
%% run in the Session owner, which saves and publishes the resulting view.
-module(ba_neighbours).
-export([initial/1,info/2,introduction/5,neighbour/4,refresh/1,encounter/2,forget/2,
         discovery_status/1,known/1,contacts/1]).

-define(STARTUP_MS,8000).
-define(ATTEMPT_MS,1000).
-define(CONTACTS,8).
%% Neighbour maintenance: an isolated Device joins again after this wait,
%% doubled after each fruitless rejoin up to the maximum.
-define(RETRY_MIN_MS,5000).
-define(RETRY_MAX_MS,60000).
%% Devices this one has dealt with, most recent first.
-define(ENCOUNTERED,64).

initial(Recent) ->
    #{encountered => [],contacts => [],active => #{},present => [],receptions => #{},
      startup => waiting,searched => false,retry_ms => ?RETRY_MIN_MS,retry => undefined,
      recent => Recent,target => min(?CONTACTS,max(1,ba_settings:app(neighbour_target,4)))}.

introduction(Peer,Attempt,Hops,Packet,S) ->
    %% Take the attempt if we can use this neighbour. Otherwise keep it moving.
    case available(Peer,S) andalso not ba_direct_path:connected(Peer) of
        true -> ba_direct_path:probe(Peer,{introduction,Attempt});
        false -> ba_gossip:continue_introduction(Attempt,Hops,Packet)
    end,
    S.

%% An introduction path is temporary until both Devices choose it.
info(path_ready,#{startup := waiting,id := Id,recent := Recent}=S) ->
    {noreply,search(lists:sublist([P || P <- Recent,P=/=Id,ba_hex:valid(P,64)],4),false,S)};
info(path_ready,S) ->
    %% A transport worker restart lost every path.
    {noreply,lost_neighbour(refresh(S#{active := #{}}))};
info({reception_event,URL,connected},#{receptions := Receptions}=S) ->
    Next = S#{receptions := Receptions#{URL => true}},
    %% A Reception that came back can introduce Devices outside the surviving
    %% local links. Start with a new sample when there are neighbour slots left.
    {noreply,case Next of
        #{startup := done,active := Active,target := Target} when map_size(Active)<Target ->
            search([],false,cancel_retry(Next));
        _ -> discover(Next)
    end};
info({search_again,Ref},#{retry := Ref,state := authorized,startup := done,active := Active,target := Target}=S)
        when map_size(Active)<Target ->
    {noreply,rejoin(S#{retry := undefined})};
info({search_again,Ref},#{retry := Ref}=S) ->
    {noreply,S#{retry := undefined}};
info({reception_event,URL,disconnected},#{receptions := Receptions}=S) ->
    {noreply,S#{receptions := maps:remove(URL,Receptions)}};
info({startup_contacts,Join,Kind,{ok,Owners}},#{id := Id,contacts := Contacts,active := Active,
        startup := #{join := Join,queue := Queue,tried := Tried}=Start}=S) ->
    Candidates = [P || P <- Owners,P=/=Id,ba_hex:valid(P,64),not ba_gossip:banned(P)],
    Fresh = [P || P <- Candidates,not maps:is_key(P,Tried),not lists:member(P,Queue),not maps:is_key(P,Active)],
    Ordered = case Kind of initial -> Queue++Fresh;refresh -> Fresh++Queue end,
    %% An empty first sample may precede the other Devices' advertisements.
    [erlang:send_after(?ATTEMPT_MS,self(),{startup_next,Join}) || Kind=:=initial,Ordered=:=[],map_size(Tried)=:=0],
    %% Media and reads can still use the bounded Reception contacts. The
    %% newest sample comes first: a later rejoin tries these.
    Next = S#{contacts := lists:sublist(Candidates++(Contacts--Candidates),?CONTACTS),
             startup := Start#{queue := lists:sublist(Ordered,?CONTACTS-map_size(Tried))}},
    {noreply,start_attempt(ba_session:publish(Next))};
info({startup_contacts,Join,initial,{error,_}},S) ->
    info({startup_contacts,Join,initial,{ok,[]}},S);
info({startup_next,Join},#{startup := #{join := Join,requested := Requested}}=S) ->
    [ba_gossip:neighbour(Peer,Join,<<"request">>) || Peer <- maps:keys(Requested),ba_direct_path:connected(Peer)],
    {noreply,start_attempt(resample(offer_neighbours(S)))};
info({startup_done,Join},#{startup := #{join := Join}}=S) ->
    {noreply,finish_startup(S)};
info({path_up,Peer,Via},S) ->
    {noreply,refresh(path_up(Peer,Via,S))};
info({path_down,Peer},#{active := Active}=S) ->
    Next = refresh(release_request(Peer,S#{active := maps:remove(Peer,Active)})),
    {noreply,case maps:is_key(Peer,Active) of
        true -> lost_neighbour(offer_neighbours(Next));
        false -> offer_neighbours(Next)
    end};
info(_,S) -> {noreply,S}.

%% One bounded join (PLAN 4c step 4): the first contacts, then the join
%% promise walks and Devices call back, until the target or the deadline.
%% At startup the saved neighbours come first and Reception is asked after the
%% first attempt. KnownFirst: Reception is asked only once Queue is used up.
search(Queue,KnownFirst,S) ->
    Join = fresh(16), Now = now_ms(),
    Start = #{join => Join,until => Now+?STARTUP_MS,next => Now,queue => Queue,known_first => KnownFirst,
              tried => #{},asked => #{},resampled => false,ready => [],requested => #{}},
    erlang:send_after(?STARTUP_MS,self(),{startup_done,Join}),
    start_attempt(S#{startup := Start}).

%% Neighbour maintenance, as Hybrid Partial View membership repairs its
%% active view: a Device that loses a neighbour after its search ended joins
%% again at once, choosing new neighbours rather than holding on to the old
%% ones. A search in progress already looks; when it ends isolated it
%% schedules the next.
lost_neighbour(#{startup := done}=S) -> rejoin(cancel_retry(S));
lost_neighbour(S) -> S.

%% The same join, from the contacts this Device already holds (the last
%% Reception sample, at most ?CONTACTS); Reception gives new ones when those
%% are used up.
rejoin(#{id := Id,contacts := Contacts,active := Active}=S) ->
    search([P || P <- Contacts,P=/=Id,not maps:is_key(P,Active)],true,S).

%% Isolated after a search: join again later, each wait twice the last.
retry_later(#{retry := undefined,retry_ms := Ms}=S) ->
    Ref = make_ref(),
    erlang:send_after(Ms,self(),{search_again,Ref}),
    S#{retry := Ref,retry_ms := min(?RETRY_MAX_MS,2*Ms)};
retry_later(S) -> S.
cancel_retry(S) -> S#{retry := undefined}.

start_attempt(#{startup := #{until := Until}}=S) ->
    case now_ms() < Until of
        true -> try_contact(discover(S),now_ms());
        false -> finish_startup(S)
    end;
start_attempt(S) -> S.
try_contact(#{startup := #{next := Next}}=S,Now) when Now<Next -> S;
try_contact(#{startup := #{queue := [Peer|Rest],tried := Tried,join := Join}=Start}=S,Now) ->
    Attempt = fresh(16),
    erlang:send_after(?ATTEMPT_MS,self(),{startup_next,Join}),
    Next = S#{startup := Start#{queue := Rest,tried := Tried#{Peer => Attempt},next := Now+?ATTEMPT_MS}},
    case ba_direct_path:connected(Peer) of
        true -> path_up(Peer,reception,Next);
        false -> ba_direct_path:probe(Peer,reception),Next
    end;
try_contact(S,_) -> S.

%% After trying a saved neighbour, start looking up fresh contacts at the next
%% attempt. Reception replies are candidates for this search only.
discover(#{startup := #{tried := Tried,queue := Queue,asked := Asked,known_first := KnownFirst}=Start,
           receptions := Receptions,active := Active,target := Target}=S) when map_size(Active)<Target ->
    Due = case KnownFirst of
        true -> Queue=:=[];
        false -> map_size(Tried)+length(Queue)<?CONTACTS andalso (Queue=:=[] orelse map_size(Tried)>0)
    end,
    case Due andalso now_ms()>=maps:get(next,Start) of
        true ->
            URLs = maps:keys(maps:without(maps:keys(Asked),Receptions)),
            lookup_contacts(initial,URLs,S),
            S#{startup := Start#{asked := maps:merge(Asked,maps:with(URLs,Receptions))}};
        false -> S
    end;
discover(S) -> S.

%% While isolated, get one newer sample if the first look was empty or two
%% attempts went by without a link. The total contact-attempt budget stands.
resample(#{startup := #{resampled := false,asked := Asked,queue := Queue,tried := Tried,until := Until}=Start,
           active := Active,receptions := Receptions}=S)
        when map_size(Active)=:=0,map_size(Asked)>0,map_size(Tried)<?CONTACTS,
             map_size(Receptions)>0,(Queue=:=[] orelse map_size(Tried)>=2) ->
    case now_ms()<Until of
        true -> lookup_contacts(refresh,maps:keys(Receptions),S),S#{startup := Start#{resampled := true}};
        false -> S
    end;
resample(S) -> S.

lookup_contacts(Kind,URLs,#{startup := #{join := Join},cap := Cap}) ->
    Self = self(),
    [ba_session_scope:spawn(fun() -> Self ! {startup_contacts,Join,Kind,ba_reception:lookup(URL,Cap)} end) || URL <- URLs].

path_up(Peer,Via,#{startup := #{join := Join,tried := Tried,ready := Ready}=Start}=S) ->
    case {maps:find(Peer,Tried),Via} of
        {{ok,Attempt},_} ->
            ba_gossip:introduce(Peer,Join,Attempt),
            offer_neighbours(S#{startup := Start#{ready := add_once(Peer,Ready)}});
        {error,{introduction,Attempt}} ->
            case lists:member(Attempt,maps:values(Tried)) of
                true -> offer_neighbours(S#{startup := Start#{ready := add_once(Peer,Ready)}});
                false -> S
            end;
        _ -> S
    end;
path_up(_,_,S) -> S.

offer_neighbours(#{startup := #{join := Join,ready := Ready,requested := Requested,until := Until}=Start,
                   target := Target,active := Active}=S) ->
    Slots = Target-map_size(Active)-map_size(Requested),
    case now_ms()<Until andalso Slots>0 of
        true ->
            Peers = lists:sublist([P || P <- Ready,not maps:is_key(P,Active),not maps:is_key(P,Requested),
                                       ba_direct_path:connected(P)],Slots),
            [ba_gossip:neighbour(P,Join,<<"request">>) || P <- Peers],
            S#{startup := Start#{ready := Ready--Peers,requested := maps:merge(Requested,maps:from_keys(Peers,true))}};
        false -> S
    end;
offer_neighbours(S) -> S.

%% An outbound request reserves a slot until it is answered or the startup
%% expires. A simultaneous request from the same Device shares that slot.
neighbour(Peer,Join,<<"request">>,S) ->
    case ba_direct_path:connected(Peer) of
        true ->
            case available(Peer,S) of
                true -> ba_gossip:neighbour(Peer,Join,<<"accepted">>),accept_neighbour(Peer,S);
                false -> ba_gossip:neighbour(Peer,Join,<<"full">>),S
            end;
        false -> S
    end;
neighbour(Peer,Join,Decision,#{startup := #{join := Join,requested := Requested,until := Until}}=S)
        when is_map_key(Peer,Requested) ->
    case now_ms()<Until andalso Decision=:= <<"accepted">> andalso ba_direct_path:connected(Peer) of
        true -> accept_neighbour(Peer,S);
        false -> offer_neighbours(release_request(Peer,S))
    end;
neighbour(_,_,_,S) -> S.

available(Peer,#{active := Active,target := Target,startup := Start}) ->
    Requested = case Start of #{requested := R} -> R;_ -> #{} end,
    %% Both ends count an edge. Leave room for arrivals after this Device
    %% finishes its own search, or a full small mesh cannot grow.
    not ba_device_state:blocked(Peer) andalso
        (maps:is_key(Peer,Active) orelse maps:is_key(Peer,Requested) orelse
         map_size(Active)+map_size(Requested)<3*Target).

accept_neighbour(Peer,#{active := Active,recent := Recent,target := Target,session := Session}=S) ->
    case maps:is_key(Peer,Active) of
        true -> S;
        false ->
            ba_direct_path:activate(Peer),
            ba_sessions:remember_peer(Session,Peer),
            Next = release_request(Peer,encounter(Peer,S#{active := Active#{Peer => true},
                        retry_ms := ?RETRY_MIN_MS,
                        recent := lists:sublist([Peer|lists:delete(Peer,Recent)],?CONTACTS)})),
            Ready = refresh(ba_session:checkpoint(Next)),
            case map_size(Active)+1>=Target of
                true -> finish_startup(Ready);
                false -> offer_neighbours(Ready)
            end
    end.

release_request(Peer,#{startup := #{requested := Requested,ready := Ready}=Start}=S) ->
    S#{startup := Start#{requested := maps:remove(Peer,Requested),ready := lists:delete(Peer,Ready)}};
release_request(_,S) -> S.

finish_startup(#{startup := #{tried := Tried,resampled := Resampled},active := Active,contacts := Contacts,target := Target}=S) ->
    ba_gossip:end_introductions(maps:values(Tried)),
    Summary=#{contacts => length(Contacts),attempts => map_size(Tried),resampled => Resampled,
              connected_contacts => length([P || P <- maps:keys(Tried),ba_direct_path:connected(P)]),
              accepted => map_size(Active)},
    Done = S#{startup := done,startup_result => Summary,searched := true},
    %% Fewer neighbours than the target (Devices that joined at the same time
    %% may not have found each other yet): look again later, with growing waits.
    case map_size(Active)<Target of true -> retry_later(Done);false -> Done end;
finish_startup(S) -> S.

%% "searching" only until the first search ends; later searches keep the
%% result shown.
discovery_status(#{active := Active}) when map_size(Active)>0 -> connected;
discovery_status(#{searched := true}) -> no_neighbours;
discovery_status(_) -> searching.

add_once(Peer,Peers) ->
    case lists:member(Peer,Peers) of true -> Peers;false -> Peers++[Peer] end.
encounter(Peer,#{encountered := Seen}=S) ->
    S#{encountered := lists:sublist([Peer|lists:delete(Peer,Seen)],?ENCOUNTERED)}.

refresh(#{state := authorized,active := Active,present := Previous}=S) ->
    Here = ba_gossip:values(<<"here">>),
    Present = lists:sort([Peer || Peer <- maps:keys(Active),ba_direct_path:connected(Peer),maps:get(Peer,Here,true)=/=false]),
    case Present=:=Previous of true -> S;false -> ba_session:publish(S#{present := Present}) end;
refresh(S) -> S.

%% Forget locally. Closing the path lets repair look for neighbours again.
forget(Peer,#{encountered := Seen,recent := Recent,session := Session}=S) ->
    ba_sessions:forget_peer(Session,Peer),
    ba_direct_path:close(Peer),
    ba_session:changed(S#{encountered := lists:delete(Peer,Seen),recent := lists:delete(Peer,Recent)}).

%% ---- Neighbours --------------------------------------------------------------------------
%% Dark Sessions: the Devices shown are this one and the ones it has bumped
%% into. There is no Manager; nobody knows the rest.
known(#{id := Id}=S) -> [Id|lists:delete(Id,maps:get(encountered,S))].
contacts(#{id := Id,encountered := Seen,contacts := Contacts}) ->
    lists:delete(Id,lists:usort(Seen++Contacts)).
fresh(N) -> binary:encode_hex(crypto:strong_rand_bytes(N)).
now_ms() -> erlang:monotonic_time(millisecond).
