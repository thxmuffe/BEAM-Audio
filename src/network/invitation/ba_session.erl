%% This Device in one Session (PLAN 4d): the context its invitation link gives
%% it. The invitation is the boundary: holding the link lets a Device derive
%% the keys, sign its own join certificate and open the Session's Reception
%% mailbox; every record and request carries the certificate. There is no
%% membership list and no signed policy. This one process owns the state;
%% privileges are in ba_privileges, the Session's name and Response time in
%% ba_session_records. Wishes, answers and bans arrive as gossip (ba_gossip
%% deliver/1); nothing here waits for another Device.
-module(ba_session).
-behaviour(gen_server).
-export([start_link/0,status/0,current/0,audio_view/0,invite/1,ban/2,forget/1,resend_chat/0,media_connected/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,format_status/1]).
%% For ba_privileges and ba_session_records, inside this process.
-export([changed/1,contacts/1]).
-define(STARTUP_MS,8000).
-define(ATTEMPT_MS,1000).
-define(CONTACTS,8).
%% Neighbour maintenance: an isolated Device joins again after this wait,
%% doubled after each fruitless rejoin up to the maximum.
-define(RETRY_MIN_MS,5000).
-define(RETRY_MAX_MS,60000).
%% Devices this one has dealt with, most recent first.
-define(ENCOUNTERED,64).
start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).
status() -> gen_server:call(ba_session_scope:ref(?MODULE),status).
audio_view() -> gen_server:call(ba_session_scope:ref(?MODULE),audio_view).
current() -> gen_server:call(ba_session_scope:ref(?MODULE),current).
invite(TTL) -> gen_server:call(ba_session_scope:ref(?MODULE),{invite,TTL}).
%% Ban (true) or Unban (false) a Device for this Session; needs the ban privilege.
ban(Device,Banned) -> gen_server:call(ba_session_scope:ref(?MODULE),{ban,Device,Banned}).
%% Forget a Device on this Device only: no privilege and no record.
forget(Device) -> gen_server:call(ba_session_scope:ref(?MODULE),{forget,Device}).
resend_chat() -> gen_server:cast(ba_session_scope:ref(?MODULE),resend_chat).
media_connected(Peer) -> gen_server:cast(ba_session_scope:ref(?MODULE),{media_connected,Peer}).

init([]) ->
    {Pub,Private} = ba_authentication:identity(),Id = binary:encode_hex(Pub),
    {ok,Config} = ba_session_scope:get_env(session_membership),
    {ok,boot(Config,#{id => Id,private => Private,rejected => 0})}.
%% Creating writes the permanent link; the creator then participates like anyone.
boot(#{mode := create,name := Name,receptions := URLs} = Config,#{id := Id} = S) ->
    ok = ba_invitation:urls(URLs),true = ba_session_records:valid_name(Name),
    Nonce = maps:get(nonce,Config,fresh(16)),Session = ba_invitation:session_id(Id,Nonce),
    case maps:find(session,Config) of {ok,Wanted} -> Session = Wanted;error -> ok end,
    I = #{<<"v">> => 1,<<"type">> => <<"invitation">>,<<"session">> => Session,<<"authority">> => Id,
          <<"nonce">> => Nonce,<<"secret">> => fresh(16),<<"receptions">> => URLs,<<"name">> => Name},
    %% The link carries no name: joiners learn it from this record.
    Started=start(ba_invitation:link(I),I,maps:get(reception,Config,hd(URLs)),S),
    publish(ba_session_records:write(<<"session_name">>,#{<<"name">> => Name},Started));
boot(#{mode := join,invitation := Link} = Config,S) ->
    {_,I} = ba_invitation:parse_invitation(Link),
    start(Link,I,maps:get(reception,Config,hd(maps:get(<<"receptions">>,I))),S).
start(Link,I,Primary,#{id := Id}=S) ->
    Session = maps:get(<<"session">>,I),URLs = maps:get(<<"receptions">>,I),true = lists:member(Primary,URLs),
    Secret = maps:get(<<"secret">>,I),Creator = maps:get(<<"authority">>,I),
    {Invitation,InvitationKey} = ba_authentication:invitation_key(Secret),
    %% Privileges survive Leave and restarts: this Device's saved promise. The
    %% creator holds every privilege until it gives one up. The name it last
    %% knew stands until gossip brings the Session's record.
    Saved = maps:get(Session,ba_device_store:load(held_privileges,#{}),#{}),
    Held = case Saved of
        #{held := H} -> ba_privileges:saved(H);
        _ when Id=:=Creator -> ba_privileges:creator();
        _ -> []
    end,
    Ready = S#{envelope => ba_authentication:envelope_key(Secret),invitation => Invitation,
        join => ba_authentication:join(Session,Id,InvitationKey),link => Link,session => Session,authority => Creator,
        cap => ba_invitation:mailbox(Secret),name => maps:get(name,Saved,maps:get(<<"name">>,I)),urls => URLs,primary => Primary,
        held => Held,settings => #{},encountered => [],contacts => [],
        state => authorized,active => #{},present => [],receptions => #{},startup => waiting,searched => false,
        retry_ms => ?RETRY_MIN_MS,retry => undefined,
        recent => maps:get(neighbours,Saved,[]),target => min(?CONTACTS,max(1,ba_settings:app(neighbour_target,4)))},
    ok = ba_reception:configure(Session,URLs,Primary,#{}),
    ok = ba_reception:advertise(maps:get(cap,Ready)),
    publish(checkpoint(ba_privileges:promise_held(Ready))).

handle_call(Request,From,S) -> audio_changed(S,on_call(Request,From,S)).
handle_cast(Request,S) -> audio_changed(S,on_cast(Request,S)).
handle_info(Message,S) -> audio_changed(S,on_info(Message,S)).

audio_changed(S,{reply,_,Next}=Result) -> audio_changed(S,Next),Result;
audio_changed(S,{noreply,Next}=Result) -> audio_changed(S,Next),Result;
audio_changed(S,S) -> ok;
audio_changed(S,Next) ->
    %% Matching the input fields first skips even building the contact list on idle ticks.
    case {S,Next} of
        {#{state := State,held := Held,encountered := Seen,contacts := Contacts},
         #{state := State,held := Held,encountered := Seen,contacts := Contacts}} -> ok;
        _ -> case audio_view(S)=:=audio_view(Next) of
            true -> ok;
            false -> ba_session_device_handler:audio_input_changed()
        end
    end.

audio_view(S) ->
    OnAir=lists:member(<<"on_air">>,maps:get(held,S)),
    Current=case S of
        #{state := authorized,session := Session} -> {ok,Session,contacts(S)};
        _ -> unavailable
    end,
    {OnAir,Current}.

on_call(audio_view,_,S) -> {reply,audio_view(S),S};
on_call(status,_,S) ->
    {reply,#{id => maps:get(id,S),session => maps:get(session,S),privileges => ba_privileges:names(maps:get(held,S)),
        grant_holders => ba_privileges:grant_holders(S),name => ba_session_records:name(S),owner => maps:get(authority,S),
        requests => ba_privileges:open_requests(S),
        state => maps:get(state,S),grant_holder_present => grant_holder_present(S),
        members => known(S),participants => maps:get(present,S),neighbour_discovery => discovery_status(S),
        device_facts => maps:with(known(S),ba_gossip:values(<<"device">>)),
        rejected => maps:get(rejected,S)},S};
on_call(current,_,#{state := authorized} = S) -> {reply,{ok,view(S)},S};
on_call(current,_,S) -> {reply,{error,maps:get(state,S)},S};
%% Every participant holds the same permanent link and may share it.
on_call({invite,_},_,S) -> {reply,{ok,maps:get(link,S)},S};
%% A ban stands against the Device's permanent ID for the Session; every
%% Device, the banned one included, acts on the record (on_cast ban_changed).
on_call({ban,Device,Banned},_,#{id := Id}=S) when is_boolean(Banned) ->
    case {Device=/=Id andalso ba_hex:valid(Device,64),ba_privileges:holds(ban,S)} of
        {false,_} -> {reply,{error,unknown_device},S};
        {true,false} -> {reply,{error,ban_privilege_required},S};
        {true,true} -> {reply,ba_gossip:observe(Device,<<"ban">>,#{<<"banned">> => Banned}),S}
    end;
on_call({forget,Device},_,#{id := Id}=S) ->
    case Device=/=Id andalso ba_hex:valid(Device,64) of
        true -> {reply,ok,forget_peer(Device,S)};
        false -> {reply,{error,unknown_device},S}
    end;
%% ---- Privileges (ba_privileges) ----------------------------------------------------------
on_call({request_privilege,Wire},_,S) -> reply(ba_privileges:request_in(Wire,S));
on_call({decline,Device,Wire},_,S) -> reply(ba_privileges:decline_in(Device,Wire,S));
on_call({change,Held,Device,Wire},_,S) -> reply(ba_privileges:change_in(Held,Device,Wire,S));
on_call({grant,Device,Wires},_,S) -> reply(ba_privileges:set_in(Device,Wires,S));
%% ---- Session records (ba_session_records) ------------------------------------------------
on_call(response_setting,_,S) -> {reply,ba_session_records:response_setting(S),S};
on_call({rename,Name},_,S) -> reply(rename(Name,S));
on_call({response_time,Request},_,S) -> reply(response_time(Request,S));
on_call(_,_,S) -> {reply,{error,unsupported},S}.
reply({Reply,S}) -> {reply,Reply,S}.

%% The chat starts after this process and may miss the first publish.
on_cast(resend_chat,#{state := authorized}=S) -> chat_view(S),{noreply,S};
on_cast({response_time,Request},S) -> {_,Next} = response_time(Request,S),{noreply,Next};
%% From gossip: another Device's wish, an answer about this Device, a ban.
on_cast({wish,Device,What,Value},#{state := authorized}=S) ->
    {noreply,wish(ba_privileges:holds(grant,S),Device,What,Value,S)};
on_cast({privilege_wish,From,Device,Wire,Rev},#{state := authorized}=S) ->
    Next = ba_privileges:wished(ba_privileges:holds(grant,S),Device,Wire,S),
    %% An automatic answer and this decision are queued in order to gossip.
    %% An open wish can continue while a manual decision is pending.
    ba_gossip:continue_wish(From,Device,Wire,Rev),
    {noreply,Next};
on_cast({answered,Wire},#{state := authorized}=S) -> {noreply,ba_privileges:answered(Wire,S)};
%% A ban about this Device sends it away; about another, it is forgotten here.
on_cast({ban_changed,Device},#{state := authorized,id := Id}=S) ->
    {noreply,case ba_gossip:banned(Device) of
        false -> S;
        true when Device=:=Id -> banned(S);
        true -> forget_peer(Device,S)
    end};
%% Gossip started after this process (or again): what this Device promised
%% and wrote before is made now (gossip sends nothing for an unchanged record).
on_cast(gossip_started,#{state := authorized,settings := Settings}=S) ->
    ba_privileges:promise_held(S),
    ba_gossip:promise(<<"here">>,true),
    maps:foreach(fun(Topic,{_,Value}) -> ba_gossip:observe(session,Topic,Value) end,Settings),
    {noreply,publish(S)};
%% Another Device's privileges or a Session setting changed (gossip).
%% A newly learned Session name is saved, for the next start.
on_cast(gossip_changed,#{state := authorized}=S) ->
    {noreply,publish(case ba_session_records:name(S)=:=maps:get(named,S,undefined) of true -> S;false -> checkpoint(S) end)};
%% A Device this one dealt with is shown locally. It is not a neighbour offer.
on_cast({encountered,Peer,_Revision},#{state := authorized}=S) ->
    {noreply,publish(encounter(Peer,S))};
%% A Device said it is here or gone (gossip): presence changes now.
on_cast(refresh,S) -> {noreply,refresh(S)};
on_cast({media_connected,Peer},#{state := authorized,session := Session}=S) ->
    ba_sessions:remember_peer(Session,Peer),{noreply,S};
on_cast({introduction,Peer,Attempt,Hops,Packet},#{state := authorized}=S) ->
    %% Take the attempt if we can use this neighbour. Otherwise keep it moving.
    case available(Peer,S) andalso not ba_direct_path:connected(Peer) of
        true -> ba_direct_path:probe(Peer,{introduction,Attempt});
        false -> ba_gossip:continue_introduction(Attempt,Hops,Packet)
    end,
    {noreply,S};
on_cast({neighbour,Peer,Join,Decision},#{state := authorized}=S) ->
    {noreply,neighbour(Peer,Join,Decision,S)};
on_cast(_,S) -> {noreply,S}.

%% An introduction path is temporary until both Devices choose it.
on_info(path_ready,#{startup := waiting,id := Id,recent := Recent}=S) ->
    {noreply,search(lists:sublist([P || P <- Recent,P=/=Id,ba_hex:valid(P,64)],4),false,S)};
on_info(path_ready,S) ->
    %% A transport worker restart lost every path.
    {noreply,lost_neighbour(refresh(S#{active := #{}}))};
on_info({reception_event,URL,connected},#{receptions := Receptions}=S) ->
    Next = S#{receptions := Receptions#{URL => true}},
    %% Isolated: a Reception that came back may know where the others are.
    {noreply,case Next of
        #{startup := done,active := Active} when map_size(Active)=:=0 -> rejoin(cancel_retry(Next));
        _ -> discover(Next)
    end};
on_info({search_again,Ref},#{retry := Ref,state := authorized,startup := done,active := Active,target := Target}=S)
        when map_size(Active)<Target ->
    {noreply,rejoin(S#{retry := undefined})};
on_info({search_again,Ref},#{retry := Ref}=S) ->
    {noreply,S#{retry := undefined}};
on_info({reception_event,URL,disconnected},#{receptions := Receptions}=S) ->
    {noreply,S#{receptions := maps:remove(URL,Receptions)}};
on_info({startup_contacts,Join,Kind,{ok,Owners}},#{id := Id,contacts := Contacts,active := Active,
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
    {noreply,start_attempt(publish(Next))};
on_info({startup_contacts,Join,initial,{error,_}},S) ->
    on_info({startup_contacts,Join,initial,{ok,[]}},S);
on_info({startup_next,Join},#{startup := #{join := Join,requested := Requested}}=S) ->
    [ba_gossip:neighbour(Peer,Join,<<"request">>) || Peer <- maps:keys(Requested),ba_direct_path:connected(Peer)],
    {noreply,start_attempt(resample(offer_neighbours(S)))};
on_info({startup_done,Join},#{startup := #{join := Join}}=S) ->
    {noreply,finish_startup(S)};
on_info({path_up,Peer,Via},S) ->
    {noreply,refresh(path_up(Peer,Via,S))};
on_info({path_down,Peer},#{active := Active}=S) ->
    Next = refresh(release_request(Peer,S#{active := maps:remove(Peer,Active)})),
    {noreply,case maps:is_key(Peer,Active) of
        true -> lost_neighbour(offer_neighbours(Next));
        false -> offer_neighbours(Next)
    end};
on_info(_,S) -> {noreply,S}.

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
                        retry := undefined,retry_ms := ?RETRY_MIN_MS,
                        recent := lists:sublist([Peer|lists:delete(Peer,Recent)],?CONTACTS)})),
            Ready = refresh(checkpoint(Next)),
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
    case Present=:=Previous of true -> S;false -> publish(S#{present := Present}) end;
refresh(S) -> S.

%% A wish heard by gossip. A grant holder (first argument) writes the Session
%% setting asked for; a privilege wish goes to ba_privileges.
wish(true,_,<<"session_name">>,#{<<"name">> := Name},S) -> element(2,rename(Name,S));
wish(true,_,<<"response_setting">>,Request,S) -> element(2,response_time(Request,S));
wish(_,_,Setting,_,S) when Setting=:= <<"session_name">>;Setting=:= <<"response_setting">> -> S;
wish(Grant,Device,Wire,_,S) -> ba_privileges:wished(Grant,Device,Wire,S).
%% Banned: this Device leaves, gives up its privileges and forgets the link.
banned(S0) ->
    S = ba_privileges:promise_held(checkpoint(S0#{held := []})),
    ba_join:ended(self()),S#{state := ended}.
%% Forgotten here: the path closes and this run's memory drops the Device.
%% Neighbour repair then looks again (path_down); a live Device may return.
forget_peer(Peer,#{encountered := Seen,recent := Recent,session := Session}=S) ->
    ba_sessions:forget_peer(Session,Peer),
    ba_direct_path:close(Peer),
    publish(checkpoint(S#{encountered := lists:delete(Peer,Seen),recent := lists:delete(Peer,Recent)})).

%% ---- Session records ---------------------------------------------------------------------
%% A grant holder writes; an on-air Device asks the grant holders.
rename(Name,#{state := authorized}=S) ->
    case {ba_session_records:valid_name(Name),ba_privileges:holds(grant,S),ba_privileges:holds(on_air,S)} of
        {false,_,_} -> {{error,invalid_session_name},S};
        {true,true,_} -> {ok,changed(ba_session_records:write(<<"session_name">>,#{<<"name">> => Name},S))};
        {true,false,true} -> {wish_aloud(<<"session_name">>,#{<<"name">> => Name}),S};
        {true,false,false} -> {{error,forbidden},S}
    end;
rename(_,S) -> {{error,forbidden},S}.
response_time(Request,#{state := authorized}=S) ->
    {Current,Auto,_,_} = ba_session_records:response_setting(S),
    case ba_session_records:response_change(Request,S) of
        {error,_}=Error -> {Error,S};
        {Current,Auto} -> {ok,S};
        {Ms,Automatic} ->
            case ba_privileges:holds(grant,S) of
                true ->
                    Next=ba_session_records:write(<<"response_setting">>,#{<<"response_ms">> => Ms,<<"automatic">> => Automatic},S),
                    ba_response_time:setting(ba_session_records:response_setting(Next)),
                    {ok,Next};
                false -> {wish_aloud(<<"response_setting">>,Request),S}
            end
    end;
response_time(_,S) -> {{error,forbidden},S}.
%% A setting this Device may not write itself, wished aloud: any grant holder
%% that hears it writes it. ok means said, not heard.
wish_aloud(Setting,Value) -> ba_gossip:promise(<<"wish:",Setting/binary>>,Value).

%% ---- Saving and publishing ---------------------------------------------------------------
%% Something this Device holds or wrote changed: saved and shown.
changed(S) -> publish(checkpoint(S)).
checkpoint(#{session := Session,link := Link,held := Held,recent := Recent}=S) ->
    Saved = ba_device_store:load(held_privileges,#{}),
    Kept = maps:from_list(lists:sublist(lists:reverse(lists:keysort(2,
        [{K,maps:get(at,V,0)} || {K,V} <- maps:to_list(maps:remove(Session,Saved))])),31)),
    Name = ba_session_records:name(S),
    ok = save(held_privileges,(maps:with(maps:keys(Kept),Saved))#{Session => #{link => Link,held => Held,name => Name,neighbours => Recent,at => erlang:system_time(second)}}),
    ba_join:remember(self(),#{name => Name,session => Session,config => #{mode => join,invitation => Link}}),S#{named => Name}.
save(Name,Data) ->
    try ba_device_store:save(Name,Data)
    catch _:_ -> exit({membership_storage_failed,Name}) end.

%% What gossip and the audio processes read: the link's namespace (Session ID,
%% public invitation key, this Device's join certificate, envelope key), the
%% neighbours, and the privileges Devices promise (PLAN 4d).
view(#{id := Id}=S) ->
    Promised = (ba_privileges:promised())#{Id => maps:get(held,S)},
    Privileges = maps:from_list([{D,maps:get(D,Promised,[])} || D <- lists:usort([Id|contacts(S)]++maps:keys(Promised))]),
    #{session => maps:get(session,S),invitation => maps:get(invitation,S),join => maps:get(join,S),
      envelope => maps:get(envelope,S),neighbours => lists:sort(maps:keys(maps:get(active,S))),contacts => contacts(S),
      device_privileges => Privileges,local_permissions => maps:get(held,S)}.
publish(#{state := authorized}=S) ->
    ba_saved_sessions:observe(maps:get(session,S),maps:get(encountered,S)),
    View = chat_view(S),
    ba_gossip:view(View),
    ba_response_time:setting(ba_session_records:response_setting(S)),S;
publish(S) -> S.
chat_view(S) ->
    chat({participants,maps:get(present,S)}),
    View = view(S),chat({session_privileges,maps:get(device_privileges,View)}),View.
chat(Event) -> case ba_session_scope:whereis(ba_chat) of undefined -> ok;Chat -> Chat ! Event,ok end.

%% ---- Neighbours --------------------------------------------------------------------------
%% Dark Sessions: the Devices shown are this one and the ones it has bumped
%% into. There is no Manager; nobody knows the rest.
known(#{id := Id}=S) -> [Id|lists:delete(Id,maps:get(encountered,S))].
contacts(#{id := Id,encountered := Seen,contacts := Contacts}) ->
    lists:delete(Id,lists:usort(Seen++Contacts)).
grant_holder_present(#{id := Self}=S) ->
    lists:any(fun(Id) -> Id=:=Self orelse lists:member(Id,maps:get(present,S)) end,ba_privileges:grant_holders(S)).
fresh(N) -> binary:encode_hex(crypto:strong_rand_bytes(N)).
now_ms() -> erlang:monotonic_time(millisecond).
format_status(Status) -> maps:map(fun(state,S) -> maps:with([id,session,state],S);(log,_) -> [];(_,_) -> redacted end,Status).
