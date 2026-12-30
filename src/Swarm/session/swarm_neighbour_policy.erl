%% Pure decisions over the Session owner's neighbour state. The caller
%% checks exclusions and link health and performs the selected action.
-module(swarm_neighbour_policy).
-export([target/1,initial/1,available/2,free_slots/1,reply/6,admit/3,present/2,path_down/2]).

-export([start/3,advance/4,contacts/3,initial_groups/2,split/3,allows_callback/4,
         candidate/4,path_up/3,ready/2,offer/3,unused/1,finish/3]).
-ifdef(TEST).
-export([queue_order/3]).
-endif.

-define(SEARCH_MS,20000).
%% Initial branch quotas and subsequent individual probes share this window.
-define(CONTACT_MS,1000).
-define(CONTACTS,8).
%% A Device below its target retries with bounded backoff; one with no
%% neighbour searches again at once (one more Reception call) while there are
%% other Devices.
-define(RETRY_MIN_MS,5000).
-define(RETRY_MAX_MS,60000).
%% A contact that did not connect during a search is tried last by the next
%% searches for ten minutes, so that live contacts are not kept waiting behind
%% Devices that have left. Reception can still name departed Devices.
-define(FAILED_MS,600000).
-define(FAILED_MAX,256).

target(N) -> min(?CONTACTS,max(1,N)).

initial(Target) ->
    #{encountered => [],contacts => [],failed => #{},active => #{},present => [],receptions => #{},
      startup => waiting,searched => false,retry_ms => ?RETRY_MIN_MS,retry => undefined,
      target => Target}.

%% Leave room for incoming neighbours after our own search ends. Crossed
%% requests for the same peer share one slot, even at capacity.
-spec available(binary(),map()) -> boolean().
available(Peer,#{active := Active,startup := Start}=S) ->
    Requested=case Start of #{requested := R} -> R;_ -> #{} end,
    is_map_key(Peer,Active) orelse is_map_key(Peer,Requested) orelse
        free_slots(S)>0.

free_slots(#{active := Active,target := Target,startup := Start}) ->
    Requested=case Start of #{requested := R} -> map_size(R);_ -> 0 end,
    max(0,2*Target-map_size(Active)-Requested).

%% Only an outstanding request in this search can turn a reply into admission.
reply(Peer,Join,Decision,Now,Connected,#{startup := #{join := Join,requested := Requested,until := Until}}=S)
        when is_map_key(Peer,Requested) ->
    case Now<Until andalso Decision=:=accepted andalso Connected(Peer) of
        true -> admit(Peer,Now,S);
        false -> {release(Peer,S),offer}
    end;
reply(_,_,_,_,_,S) -> {S,wait}.

%% Also used for an incoming request or a previously admitted path restored
%% after a restart. In those cases the caller checks capacity and exclusions.
admit(Peer,_,#{active := Active}=S) when is_map_key(Peer,Active) -> {S,wait};
admit(Peer,Now,#{active := Active,target := Target}=S) ->
    Next=release(Peer,S#{active := Active#{Peer => true},retry_ms := ?RETRY_MIN_MS}),
    Action=case map_size(Active)+1>=Target of true -> finish;false -> offer end,
    {progress(Now,Next),{activate,Action}}.

%% An accepted peer can lose its link before the owner processes path_down.
present(Connected,#{active := Active}) ->
    lists:sort(lists:filter(Connected,maps:keys(Active))).

release(Peer,#{startup := #{requested := Requested,ready := Ready}=Start}=S) ->
    S#{startup := Start#{requested := maps:remove(Peer,Requested),ready := lists:delete(Peer,Ready)}};
release(_,S) -> S.

%% Losing the current probe advances this search. Only a lost active
%% neighbour can start another search once the previous one has finished.
-spec path_down(binary(),map()) -> {map(),advance | search | offer}.
path_down(Peer,#{active := Active}=S) ->
    Remaining=maps:remove(Peer,Active),
    Next=release(Peer,S#{active := Remaining}),
    case Next of
        #{startup := #{contact := {Peer,_,_}}=Start} ->
            {Next#{startup := Start#{contact := undefined}},advance};
        #{startup := done,target := Target} when is_map_key(Peer,Active),map_size(Remaining)<Target ->
            {Next,search};
        _ -> {Next,offer}
    end.

%% One admission ID per search. Initial introductions can have separate IDs.
%% Progress extends sequential probes only. The initial split has a fixed deadline.
start(Join,Now,S) ->
    Start=#{join => Join,until => Now+?SEARCH_MS,contact => undefined,queue => [],
            lookup => undefined,lookups => 0,tried => [],peers => #{},ready => [],requested => #{}},
    S#{startup := Start,retry := undefined}.

%% Read only the peers needed for this decision. Tests supply fixed
%% predicates instead of live exclusions and connectivity.
-type action() :: wait | finish | {lookup,binary()} | {probe,binary()} | {introduce,binary(),binary()}.
-spec advance(integer(),fun((binary()) -> boolean()),fun((binary()) -> boolean()),map()) -> {map(),action()}.
advance(Now,_,_,#{startup := #{until := Until},active := Active,target := Target}=S)
        when Now>=Until;map_size(Active)>=Target -> {S,finish};
advance(Now,_,_,#{startup := #{contact := {_,Until,_}}}=S) when Now<Until -> {S,wait};
advance(Now,Blocked,Connected,#{startup := #{contact := {_,_,split},join := Join,queue := [],tried := Roots}=Start}=S) ->
    %% No spare contact. Ask one live root again without quotas.
    case lists:filter(Connected,Roots) of
        [Peer|_] ->
            Next=Start#{contact := {Peer,Now+?CONTACT_MS,collecting}},
            {S#{startup := Next},{introduce,Peer,Join}};
        [] -> select_contact(Now,Blocked,S#{startup := Start#{contact := undefined}})
    end;
advance(Now,Blocked,_,#{startup := Start}=S) when is_map(Start) ->
    select_contact(Now,Blocked,S#{startup := Start#{contact := undefined}});
advance(_,_,_,S) -> {S,wait}.

select_contact(Now,Blocked,#{startup := #{queue := [Peer|Rest],tried := Tried}=Start,active := Active}=S) ->
    Next=Start#{queue := Rest},
    case is_map_key(Peer,Active) orelse Blocked(Peer) of
        true -> select_contact(Now,Blocked,S#{startup := Next});
        false ->
            Probe=Next#{tried := add_once(Peer,Tried),contact := {Peer,Now+?CONTACT_MS,probing}},
            {S#{startup := Probe},{probe,Peer}}
    end;
%% Refresh once after trying the first list. Keep the same admission ID,
%% deadline and outstanding requests. Without Reception, reuse known peers.
select_contact(_,_,#{startup := #{lookup := undefined,lookups := N,tried := Tried}=Start,
                             primary := Primary,receptions := Receptions}=S)
        when N=:=0; N=:=1,Tried=/=[],map_size(Receptions)>0 ->
    URLs=[Primary|lists:delete(Primary,maps:keys(Receptions))],
    case [U || U <- URLs,is_map_key(U,Receptions)] of
        [URL|_] -> {S#{startup := Start#{lookup := URL,lookups := N+1}},{lookup,URL}};
        [] -> {S,wait}
    end;
select_contact(Now,Blocked,#{startup := #{lookup := undefined,named := Named}=Start,active := Active}=S) ->
    case [P || P <- Named,not is_map_key(P,Active),not Blocked(P)] of
        [] -> {S,wait};
        Again -> select_contact(Now,Blocked,S#{startup := Start#{queue := Again}})
    end;
select_contact(_,_,S) -> {S,wait}.

contacts(Candidates,Now,#{contacts := Contacts,active := Active,startup := #{tried := Tried}=Start}=S) ->
    Fresh=[P || P <- Candidates,not is_map_key(P,Active),not lists:member(P,Tried)],
    Queue=queue_order(lists:uniq(Fresh),maps:get(failed,S,#{}),Now),
    Named=lists:sublist(lists:uniq(Candidates++maps:get(named,Start,[])),?CONTACTS),
    S#{contacts := lists:sublist(Candidates++(Contacts--Candidates),?CONTACTS),
       startup := Start#{queue := Queue,named => Named}}.

%% Only diversify the first join at the default target. Reserve one place
%% per root and take the first 2, 1 and 1 distinct callbacks respectively.
initial_groups(Now,#{searched := false,target := 7,active := Active,
                 startup := #{until := Until,tried := [],queue := [A,B,C|Rest]}}) when Now<Until,map_size(Active)=:=0 ->
    {[{A,2},{B,1},{C,1}],Rest};
initial_groups(_,_) -> none.

split({Branches,Rest},Now,#{startup := Start}=S) ->
    Roots=[P || {P,_} <- Branches],
    Split=Start#{queue := Rest,tried := Roots,groups => maps:from_list(Branches),
                 contact := {undefined,Now+?CONTACT_MS,split}},
    S#{startup := Split}.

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

path_up(Peer,Now,#{startup := #{join := Join,until := Until,contact := {Peer,_,probing}}=Start}=S) ->
    case Now<Until of
        true ->
            Collect=Start#{contact := {Peer,Now+?CONTACT_MS,collecting}},
            {candidate(Peer,true,Now,S#{startup := Collect}),{introduce,Join}};
        false -> {S,finish}
    end;
path_up(Peer,_,#{startup := #{peers := Peers}}=S) when is_map_key(Peer,Peers) -> {S,ready};
path_up(Peer,Now,#{startup := #{join := Join,until := Until,tried := Tried}=Start}=S) ->
    case Now<Until andalso lists:member(Peer,Tried) of
        true ->
            {Id,_}=maps:get(Peer,maps:get(groups,Start,#{}),{Join,0}),
            {candidate(Peer,true,Now,S),{introduce,Id}};
        false -> {S,wait}
    end;
path_up(_,_,S) -> {S,wait}.

candidate(Peer,_,_,#{startup := #{peers := Peers}}=S) when is_map_key(Peer,Peers) -> S;
candidate(Peer,Branch,Now,#{startup := #{peers := Peers}=Start}=S) ->
    progress(Now,S#{startup := Start#{peers := Peers#{Peer => Branch}}}).

progress(Now,#{startup := #{contact := {Peer,_,collecting}}=Start}=S) ->
    S#{startup := Start#{contact := {Peer,Now+?CONTACT_MS,collecting}}};
progress(_,S) -> S.

ready(Peer,#{startup := #{ready := Ready}=Start}=S) ->
    S#{startup := Start#{ready := add_once(Peer,Ready)}}.

offer(Now,Connected,#{startup := #{ready := Ready,requested := Requested,until := Until}=Start,
                      target := Target,active := Active}=S) ->
    Slots=Target-map_size(Active)-map_size(Requested),
    case Now<Until andalso Slots>0 of
        true ->
            Peers=lists:sublist([P || P <- Ready,not is_map_key(P,Active),
                                 not is_map_key(P,Requested),Connected(P)],Slots),
            Next=Start#{ready := Ready--Peers,requested := maps:merge(Requested,maps:from_keys(Peers,true))},
            {S#{startup := Next},Peers};
        false -> {S,[]}
    end;
offer(_,_,S) -> {S,[]}.

unused(#{startup := #{tried := Tried,peers := Peers},active := Active}) ->
    [P || P <- Tried,not is_map_key(P,Active),not is_map_key(P,Peers)].

finish(Now,Connected,#{startup := #{tried := Tried},active := Active,contacts := Contacts,
                       target := Target,retry_ms := Delay}=S) ->
    Summary=#{contacts => length(Contacts),attempts => length(Tried),
              connected_contacts => length(Connected),accepted => map_size(Active)},
    Failed=remember_failed(unused(S)--Connected,Now,maps:get(failed,S,#{})),
    Done=S#{startup := done,startup_result => Summary,searched := true,failed => Failed},
    case map_size(Active)<Target of
        false -> {Done,stop};
        true when map_size(Active)=:=0,Tried=/=[] -> {Done,{retry,0}};
        true -> {Done#{retry_ms := min(?RETRY_MAX_MS,2*Delay)},{retry,Delay}}
    end.

remember_failed(Peers,Now,Failed) ->
    Old=maps:filter(fun(_,Until) -> Until>Now end,Failed),
    New=maps:merge(Old,maps:from_keys(Peers,Now+?FAILED_MS)),
    case map_size(New)>?FAILED_MAX of
        true -> maps:from_list(lists:sublist(lists:reverse(lists:keysort(2,maps:to_list(New))),?FAILED_MAX));
        false -> New
    end.

%% Contacts that failed recently go last, in the order Reception named them.
queue_order(Peers,Failed,Now) ->
    {Bad,Good}=lists:partition(fun(P) -> maps:get(P,Failed,Now)>Now end,Peers),
    Good++Bad.

add_once(Peer,Peers) ->
    case lists:member(Peer,Peers) of true -> Peers;false -> Peers++[Peer] end.
