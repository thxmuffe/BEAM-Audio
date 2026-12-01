%% This Device in one Session (PLAN 4d): the context its invitation link gives
%% it. The invitation is the boundary: holding the link lets a Device derive
%% the keys, sign its own join certificate and open the Session's Reception
%% mailbox; every record and request carries the certificate. There is no
%% membership list and no signed policy. This one process owns the state;
%% privileges and the request board are in ba_privileges, the Session's name
%% and Response time in ba_session_records.
-module(ba_session).
-behaviour(gen_server).
-export([start_link/0,status/0,current/0,audio_view/0,invite/1,revoke/1,kick_everyone/0,resend_chat/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,format_status/1]).
%% Executor of Session requests about privileges and the board (ba_requests).
-export([execute/3]).
%% For ba_privileges and ba_session_records, inside this process.
-export([changed/1,contacts/1]).
%% Pure, for tests.
-export([select/5]).
-define(LOOKUP_MS,2000).
%% The active view (PLAN 4c step 4, after the Hybrid Partial View protocol): the neighbours gossip and
%% direct paths go to. A neighbour not heard for ?LOST_MS and without a
%% connected path is lost; it is replaced from the Devices known, and not
%% taken back for ?COOLDOWN_MS unless it is heard again.
-define(ACTIVE,8).
-define(LOST_MS,30000).
-define(COOLDOWN_MS,300000).
-define(REFRESH_MS,2000).
%% Reception is asked only while this Device has no neighbour: at once, then
%% less often, up to every ?LOOKUP_MAX_MS; or when a present Device has been
%% silent for ?SUSPECT_MS (at most that often), to tell a crash from quiet.
-define(LOOKUP_MAX_MS,30000).
-define(SUSPECT_MS,10000).
%% Devices this one has dealt with, most recent first.
-define(ENCOUNTERED,64).
%% Devices Reception reports reachable on the Session mailbox (a neighbour source).
-define(REACHABLE,32).
start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).
status() -> gen_server:call(ba_session_scope:ref(?MODULE),status).
audio_view() -> gen_server:call(ba_session_scope:ref(?MODULE),audio_view).
current() -> gen_server:call(ba_session_scope:ref(?MODULE),current).
invite(TTL) -> gen_server:call(ba_session_scope:ref(?MODULE),{invite,TTL}).
revoke(Device) -> gen_server:call(ba_session_scope:ref(?MODULE),{revoke,Device}).
kick_everyone() -> gen_server:call(ba_session_scope:ref(?MODULE),kick_everyone).
resend_chat() -> gen_server:cast(ba_session_scope:ref(?MODULE),resend_chat).
execute(_Peer,Payload,_Context) -> gen_server:cast(ba_session_scope:ref(?MODULE),{session_request,_Peer,Payload}).

init([]) ->
    {Pub,Private} = ba_authentication:identity(),Id = binary:encode_hex(Pub),
    {ok,Config} = ba_session_scope:get_env(session_membership),
    S = boot(Config,#{id => Id,private => Private,rejected => 0}),
    erlang:send_after(250,self(),tick),{ok,S}.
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
        #{held := H} -> H;
        _ when Id=:=Creator -> ba_privileges:creator();
        _ -> []
    end,
    Ready = S#{envelope => ba_authentication:envelope_key(Secret),invitation => Invitation,
        join => ba_authentication:join(Session,Id,InvitationKey),link => Link,session => Session,authority => Creator,
        cap => ba_invitation:mailbox(Secret),name => maps:get(name,Saved,maps:get(<<"name">>,I)),urls => URLs,primary => Primary,
        held => Held,settings => #{},reachable => #{},encountered => [],board => ba_request_board:new(),
        state => authorized,active => #{},dropped => #{},present => [],looked => #{},last_lookup => now_ms(),
        next_lookup => now_ms(),lookup_backoff => ?LOOKUP_MS,last_refresh => now_ms(),last_expire => now_ms()},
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
        {#{state := State,held := Held,encountered := Seen,reachable := Routes},
         #{state := State,held := Held,encountered := Seen,reachable := Routes}} -> ok;
        _ -> case audio_view(S)=:=audio_view(Next) of
            true -> ok;
            false -> ba_device_handler:audio_input_changed()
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
        members => known(S),participants => maps:get(present,S),
        device_facts => maps:with(known(S),ba_gossip:values(<<"device">>)),
        rejected => maps:get(rejected,S)},S};
on_call(current,_,#{state := authorized} = S) -> {reply,{ok,view(S)},S};
on_call(current,_,S) -> {reply,{error,maps:get(state,S)},S};
%% Every participant holds the same permanent link and may share it.
on_call({invite,_},_,S) -> {reply,{ok,maps:get(link,S)},S};
%% Every other Device is asked to leave; anyone may rejoin with the link.
on_call(kick_everyone,_,S) ->
    case ba_privileges:holds(kick_everyone,S) of
        false -> {reply,{error,kick_everyone_privilege_required},S};
        true ->
            %% Sent before this Device's own Session stops with it.
            _=ba_gossip:request_now(contacts(S),#{<<"kind">> => <<"ended">>}),
            {reply,ok,S}
    end;
%% A kick asks the Device to leave; it may return through the invitation link.
on_call({revoke,Device},_,#{id := Id}=S) ->
    case {Device=/=Id andalso ba_hex:valid(Device,64),ba_privileges:holds(grant,S) orelse ba_privileges:holds(kick_everyone,S)} of
        {false,_} -> {reply,{error,invalid_revocation},S};
        {true,false} -> {reply,{error,kick_privilege_required},S};
        {true,true} -> {reply,ba_gossip:request(Device,#{<<"kind">> => <<"ended">>}),S}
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
%% A Session request addressed to this Device (ba_requests): followed.
on_cast({session_request,Peer,Payload},#{state := authorized}=S) ->
    try {noreply,session_request(Peer,Payload,S)}
    catch exit:{membership_storage_failed,_}=Reason -> exit(Reason);
          _:_ -> {noreply,S#{rejected := maps:get(rejected,S)+1}}
    end;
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
%% A Device this one dealt with: board entries and privileges reach it by gossip.
on_cast({encountered,Peer,_Revision},#{state := authorized}=S) ->
    Seen = lists:sublist([Peer|lists:delete(Peer,maps:get(encountered,S))],?ENCOUNTERED),
    %% A Device met is a candidate neighbour at once (it may be a newcomer
    %% introducing itself).
    {noreply,publish(refresh(S#{encountered := Seen}))};
%% A Device said it is here or gone (gossip): presence changes now.
on_cast(refresh,S) -> {noreply,refresh(S)};
on_cast(_,S) -> {noreply,S}.

on_info(tick,S0) ->
    Now = now_ms(),
    S1 = case Now-maps:get(last_expire,S0) >= ?LOOKUP_MS of
        true -> S0#{board := ba_request_board:expire(maps:get(board,S0),erlang:system_time(second)),last_expire := Now};
        false -> S0
    end,
    S2 = case Now-maps:get(last_refresh,S1) >= ?REFRESH_MS of
        true -> refresh(S1#{last_refresh := Now});
        false -> S1
    end,
    erlang:send_after(250,self(),tick),{noreply,suspect(lookup(S2))};
on_info({reception_event,_,connected},S) ->
    %% A Reception became usable: ask it now if this Device has no neighbour.
    {noreply,lookup(S#{next_lookup := now_ms()})};
on_info({reception_event,_,_},S) -> {noreply,S};
on_info({lookup,URL,{ok,Owners}},#{id := Id,reachable := Reachable}=S) when is_list(Owners) ->
    Present = [O || O <- lists:usort(Owners),O=/=Id,ba_hex:valid(O,64)],
    %% A sticky random sample (peer sampling): keep neighbours still present,
    %% fill free places at random. Nobody needs the whole Session.
    Kept = [O || O <- maps:get(URL,Reachable,[]),lists:member(O,Present)],
    Fresh = [O || {_,O} <- lists:sort([{rand:uniform(),O} || O <- Present--Kept])],
    Found = lists:sort(lists:sublist(Kept++Fresh,?REACHABLE)),
    %% What the Session mailbox showed, and when: presence until gossip says more.
    {noreply,refresh(S#{reachable := Reachable#{URL => Found},looked := (maps:get(looked,S))#{URL => {now_ms(),Present}}})};
on_info({lookup,_,_},S) -> {noreply,S};
on_info(_,S) -> {noreply,S}.

%% Reception lists Devices present on the Session mailbox: first contacts,
%% not a membership list. Asked only while the active view is empty (joining,
%% or every neighbour lost; PLAN 4c step 5); lookups run outside this process.
lookup(#{state := authorized,active := Active,next_lookup := At,lookup_backoff := Backoff}=S) when map_size(Active)=:=0 ->
    case now_ms() >= At of
        true -> discover(S),S#{next_lookup := now_ms()+Backoff,lookup_backoff := min(?LOOKUP_MAX_MS,Backoff*2),last_lookup := now_ms()};
        false -> S
    end;
lookup(S) -> S#{lookup_backoff := ?LOOKUP_MS}.
%% A present Device silent for ?SUSPECT_MS: crashed, or only quiet (gossip
%% sends nothing while records agree)? The Session mailbox tells.
suspect(#{state := authorized,present := Present,last_lookup := Last}=S) ->
    Now = now_ms(),Heard = ba_gossip:heard(),
    case Now-Last >= ?SUSPECT_MS andalso lists:any(fun(P) -> maps:get(P,Heard,infinity) >= ?SUSPECT_MS end,Present) of
        true -> discover(S),S#{last_lookup := Now};
        false -> S
    end;
suspect(S) -> S.
discover(#{urls := URLs,cap := Cap}) ->
    Self = self(),
    [ba_session_scope:spawn(fun() ->
        Self ! {lookup,URL,try ba_reception:lookup(URL,Cap) catch _:_ -> {error,unavailable} end}
    end) || URL <- URLs],ok.

%% ---- Active view ---------------------------------------------------------------------------
%% Known Devices: met in gossip, found through Reception, or heard of through
%% their own `device` promise (the passive view; gossip spreads those, so no
%% separate shuffle is needed). A Device is present while it was heard in the
%% last ?LOST_MS, has a connected direct path, or a recent look at the Session
%% mailbox listed it; not when it promised it left (`here` false: Leave and
%% shutdown say so at once), and not when the newest look missed it and
%% nothing was heard from it since (a crash). Published on change.
refresh(#{state := authorized,id := Id}=S) ->
    Now = now_ms(),
    Heard = ba_gossip:heard(),
    Paths = try ba_direct_path:status() catch exit:_ -> #{} end,
    Here = ba_gossip:values(<<"here">>),
    Looks = maps:values(maps:get(looked,S)),
    Listed = fun(P) -> lists:any(fun({At,Owners}) -> Now-At < ?LOST_MS andalso lists:member(P,Owners) end,Looks) end,
    %% Missed by a look made after it was last heard.
    Missed = fun(P) -> Looks=/=[] andalso not Listed(P) andalso
        case maps:find(P,Heard) of
            {ok,Age} -> lists:any(fun({At,_}) -> At > Now-Age end,Looks);
            error -> true  % never heard, and not in the mailbox
        end end,
    Alive = fun(P) -> maps:get(P,Here,true)=/=false andalso not Missed(P) andalso (maps:get(P,Heard,infinity) < ?LOST_MS
        orelse maps:get(state,maps:get(P,Paths,#{}),none)=:=connected orelse Listed(P)) end,
    Known = lists:usort(maps:get(encountered,S)++reachable(S)++maps:keys(ba_gossip:values(<<"device">>)))--[Id],
    {Active,Dropped} = select(maps:get(active,S),Known,Alive,maps:get(dropped,S),Now),
    Present = [P || P <- Known,Alive(P)],
    case Active=:=maps:get(active,S) andalso Present=:=maps:get(present,S) of
        true -> S#{dropped := Dropped};
        false -> publish(S#{active := Active,dropped := Dropped,present := Present})
    end;
refresh(S) -> S.
%% The active view after one look: neighbours still alive (or added less than
%% ?LOST_MS ago) stay; the lost cool down; free places are filled at random
%% from the known, leaving out the cooling unless they are alive again.
select(Active,Known,Alive,Dropped0,Now) ->
    Dropped1 = maps:filter(fun(_,Until) -> Until > Now end,Dropped0),
    {Keep,Lost} = maps:fold(fun(P,Since,{K,L}) ->
        case Alive(P) orelse Now-Since < ?LOST_MS of true -> {K#{P => Since},L};false -> {K,[P|L]} end
    end,{#{},[]},Active),
    Dropped = lists:foldl(fun(P,D) -> D#{P => Now+?COOLDOWN_MS} end,Dropped1,Lost),
    Pool = [P || P <- Known,not maps:is_key(P,Keep),not maps:is_key(P,Dropped) orelse Alive(P)],
    Fill = lists:sublist([P || {_,P} <- lists:sort([{rand:uniform(),P} || P <- Pool])],max(0,?ACTIVE-map_size(Keep))),
    {maps:merge(Keep,maps:from_list([{P,Now} || P <- Fill])),Dropped}.

session_request(_,#{<<"kind">> := <<"board">>,<<"entries">> := Packets},S) -> ba_privileges:board_in(Packets,S);
%% A grant holder gave or took one of this Device's privileges.
session_request(_,#{<<"kind">> := <<"privilege">>,<<"privilege">> := Wire,<<"held">> := Held},S) ->
    ba_privileges:set_held(Wire,Held,S);
session_request(_,#{<<"kind">> := <<"response_request">>}=Request,S) ->
    true = ba_privileges:holds(grant,S),
    {_,Next} = response_time(maps:remove(<<"kind">>,Request),S),Next;
session_request(_,#{<<"kind">> := <<"rename_request">>,<<"name">> := Name},S) ->
    true = ba_privileges:holds(grant,S),
    {_,Next} = rename(Name,S),Next;
%% Kicked: this Device leaves and gives up its privileges; it may rejoin.
session_request(_,#{<<"kind">> := <<"ended">>},S0) ->
    S = ba_privileges:promise_held(checkpoint(S0#{held := []})),
    ba_join:ended(self()),S#{state := ended}.

%% ---- Session records ---------------------------------------------------------------------
%% A grant holder writes; an on-air Device asks the grant holders.
rename(Name,#{state := authorized}=S) ->
    case {ba_session_records:valid_name(Name),ba_privileges:holds(grant,S),ba_privileges:holds(on_air,S)} of
        {false,_,_} -> {{error,invalid_session_name},S};
        {true,true,_} -> {ok,changed(ba_session_records:write(<<"session_name">>,#{<<"name">> => Name},S))};
        {true,false,true} -> {ask_holders(#{<<"kind">> => <<"rename_request">>,<<"name">> => Name},S),S};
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
                false -> {ask_holders(Request#{<<"kind">> => <<"response_request">>},S),S}
            end
    end;
response_time(_,S) -> {{error,forbidden},S}.
%% Sent to each grant holder in contact; each decides it. ok is local
%% acceptance, not remote receipt.
ask_holders(Payload,#{id := Id}=S) ->
    case [H || H <- ba_privileges:grant_holders(S),H=/=Id,lists:member(H,contacts(S))] of
        [] -> {error,grant_holder_unavailable};
        Holders -> [ba_gossip:request(H,Payload) || H <- Holders],ok
    end.

%% ---- Saving and publishing ---------------------------------------------------------------
%% Something this Device holds or wrote changed: saved and shown.
changed(S) -> publish(checkpoint(S)).
checkpoint(#{session := Session,link := Link,held := Held}=S) ->
    Saved = ba_device_store:load(held_privileges,#{}),
    Kept = maps:from_list(lists:sublist(lists:reverse(lists:keysort(2,
        [{K,maps:get(at,V,0)} || {K,V} <- maps:to_list(maps:remove(Session,Saved))])),31)),
    Name = ba_session_records:name(S),
    ok = save(held_privileges,(maps:with(maps:keys(Kept),Saved))#{Session => #{link => Link,held => Held,name => Name,at => erlang:system_time(second)}}),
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
    ba_saved_sessions:observe(maps:get(session,S),ba_session_records:name(S),maps:get(encountered,S)),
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
reachable(#{reachable := R}) -> lists:usort(lists:append(maps:values(R))).
contacts(#{id := Id}=S) -> lists:delete(Id,lists:usort(maps:get(encountered,S)++reachable(S))).
grant_holder_present(#{id := Self}=S) ->
    lists:any(fun(Id) -> Id=:=Self orelse lists:member(Id,maps:get(present,S)) end,ba_privileges:grant_holders(S)).
fresh(N) -> binary:encode_hex(crypto:strong_rand_bytes(N)).
now_ms() -> erlang:monotonic_time(millisecond).
format_status(Status) -> maps:map(fun(state,S) -> maps:with([id,session,state],S);(log,_) -> [];(_,_) -> redacted end,Status).
