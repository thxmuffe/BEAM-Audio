%% This Device in one Session (PLAN 4d): the context its invitation link gives
%% it. The invitation is the boundary: holding the link lets a Device derive
%% the keys, sign its own join certificate and open the Session's Reception
%% mailbox; every record and request carries the certificate. There is no
%% membership list and no signed policy. This one process owns the state;
%% privileges and the request board are in ba_privileges, the Session's name
%% and Response time in ba_session_records.
-module(ba_session).
-behaviour(gen_server).
-export([start_link/0,status/0,current/0,invite/1,revoke/1,kick_everyone/0,resend_chat/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,format_status/1]).
%% Executor of Session requests about privileges and the board (ba_requests).
-export([execute/3]).
%% For ba_privileges and ba_session_records, inside this process.
-export([changed/1,contacts/1]).
-define(LOOKUP_MS,2000).
%% Devices this one has dealt with, most recent first.
-define(ENCOUNTERED,64).
%% Devices Reception reports reachable on the Session mailbox (a neighbour source).
-define(REACHABLE,32).
start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).
status() -> gen_server:call(ba_session_scope:ref(?MODULE),status).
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
        state => authorized,until => infinity,last_lookup => now_ms()-?LOOKUP_MS},
    ok = ba_reception:configure(Session,URLs,Primary,#{}),
    ok = ba_reception:advertise(maps:get(cap,Ready)),
    publish(checkpoint(ba_privileges:promise_held(Ready))).

handle_call(status,_,S) ->
    {reply,#{id => maps:get(id,S),session => maps:get(session,S),privileges => ba_privileges:names(maps:get(held,S)),
        grant_holders => ba_privileges:grant_holders(S),name => ba_session_records:name(S),owner => maps:get(authority,S),
        requests => ba_privileges:open_requests(S),
        state => maps:get(state,S),grant_holder_present => grant_holder_present(S),
        members => known(S),participants => reachable(S),
        device_facts => maps:with(known(S),ba_gossip:values(<<"device">>)),
        rejected => maps:get(rejected,S)},S};
handle_call(current,_,#{state := authorized} = S) -> {reply,{ok,view(S)},S};
handle_call(current,_,S) -> {reply,{error,maps:get(state,S)},S};
%% Every participant holds the same permanent link and may share it.
handle_call({invite,_},_,S) -> {reply,{ok,maps:get(link,S)},S};
%% Every other Device is asked to leave; anyone may rejoin with the link.
handle_call(kick_everyone,_,S) ->
    case ba_privileges:holds(kick_everyone,S) of
        false -> {reply,{error,kick_everyone_privilege_required},S};
        true ->
            %% Sent before this Device's own Session stops with it.
            _=ba_gossip:request_now(contacts(S),#{<<"kind">> => <<"ended">>}),
            {reply,ok,S}
    end;
%% A kick asks the Device to leave; it may return through the invitation link.
handle_call({revoke,Device},_,#{id := Id}=S) ->
    case {Device=/=Id andalso ba_hex:valid(Device,64),ba_privileges:holds(grant,S) orelse ba_privileges:holds(kick_everyone,S)} of
        {false,_} -> {reply,{error,invalid_revocation},S};
        {true,false} -> {reply,{error,kick_privilege_required},S};
        {true,true} -> {reply,ba_session_control:session_request([Device],#{<<"kind">> => <<"ended">>}),S}
    end;
%% ---- Privileges (ba_privileges) ----------------------------------------------------------
handle_call({request_privilege,Wire},_,S) -> reply(ba_privileges:request_in(Wire,S));
handle_call({decline,Device,Wire},_,S) -> reply(ba_privileges:decline_in(Device,Wire,S));
handle_call({change,Held,Device,Wire},_,S) -> reply(ba_privileges:change_in(Held,Device,Wire,S));
handle_call({grant,Device,Wires},_,S) -> reply(ba_privileges:set_in(Device,Wires,S));
%% ---- Session records (ba_session_records) ------------------------------------------------
handle_call(response_setting,_,S) -> {reply,ba_session_records:response_setting(S),S};
handle_call({rename,Name},_,S) -> reply(rename(Name,S));
handle_call({response_time,Request},_,S) -> reply(response_time(Request,S));
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
reply({Reply,S}) -> {reply,Reply,S}.

%% The chat starts after this process and may miss the first publish.
handle_cast(resend_chat,#{state := authorized}=S) -> chat_view(S),{noreply,S};
handle_cast({response_time,Request},S) -> {_,Next} = response_time(Request,S),{noreply,Next};
%% A Session request addressed to this Device (ba_requests): followed.
handle_cast({session_request,Peer,Payload},#{state := authorized}=S) ->
    try {noreply,session_request(Peer,Payload,S)}
    catch exit:{membership_storage_failed,_}=Reason -> exit(Reason);
          _:_ -> {noreply,S#{rejected := maps:get(rejected,S)+1}}
    end;
%% Gossip started after this process (or again): what this Device promised
%% and wrote before is made now (gossip sends nothing for an unchanged record).
handle_cast(gossip_started,#{state := authorized,settings := Settings}=S) ->
    ba_privileges:promise_held(S),
    maps:foreach(fun(Topic,{_,Value}) -> ba_gossip:observe(session,Topic,Value) end,Settings),
    {noreply,publish(S)};
%% Another Device's privileges or a Session setting changed (gossip).
%% A newly learned Session name is saved, for the next start.
handle_cast(gossip_changed,#{state := authorized}=S) ->
    {noreply,publish(case ba_session_records:name(S)=:=maps:get(named,S,undefined) of true -> S;false -> checkpoint(S) end)};
%% A Device this one dealt with: board entries and privileges reach it by gossip.
handle_cast({encountered,Peer,_Revision},#{state := authorized}=S) ->
    Seen = lists:sublist([Peer|lists:delete(Peer,maps:get(encountered,S))],?ENCOUNTERED),
    {noreply,publish(S#{encountered := Seen})};
handle_cast(_,S) -> {noreply,S}.

handle_info(tick,S0) ->
    Now = now_ms(),
    S2 = case Now-maps:get(last_lookup,S0) >= ?LOOKUP_MS of
        true -> Sec = erlang:system_time(second),
            discover(S0#{board := ba_request_board:expire(maps:get(board,S0),Sec)});
        false -> S0
    end,
    erlang:send_after(250,self(),tick),{noreply,S2};
handle_info({reception_event,_,connected},S) ->
    %% Do not wait for the next lookup after a Reception becomes usable.
    {noreply,discover(S)};
handle_info({reception_event,_,_},S) -> {noreply,S};
handle_info({lookup,URL,{ok,Owners}},#{id := Id,reachable := Reachable}=S) when is_list(Owners) ->
    Present = [O || O <- lists:usort(Owners),O=/=Id,ba_hex:valid(O,64)],
    %% A sticky random sample (peer sampling): keep neighbours still present,
    %% fill free places at random. Nobody needs the whole Session.
    Kept = [O || O <- maps:get(URL,Reachable,[]),lists:member(O,Present)],
    Fresh = [O || {_,O} <- lists:sort([{rand:uniform(),O} || O <- Present--Kept])],
    Found = lists:sort(lists:sublist(Kept++Fresh,?REACHABLE)),
    case maps:get(URL,Reachable,[])=:=Found of
        true -> {noreply,S};
        false -> {noreply,publish(S#{reachable := Reachable#{URL => Found}})}
    end;
handle_info({lookup,_,_},S) -> {noreply,S};
handle_info(_,S) -> {noreply,S}.

%% Reception lists Devices present on the Session mailbox: neighbours to reach,
%% not a membership list. Lookups run outside this process.
discover(#{state := authorized,urls := URLs,cap := Cap}=S) ->
    Self = self(),
    [ba_session_scope:spawn(fun() ->
        Self ! {lookup,URL,try ba_reception:lookup(URL,Cap) catch _:_ -> {error,unavailable} end}
    end) || URL <- URLs],
    S#{last_lookup := now_ms()};
discover(S) -> S#{last_lookup := now_ms()}.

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
    notify(membership_invalidated),ba_join:ended(self()),S#{state := ended,until := 0}.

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
        Holders -> ba_session_control:session_request(Holders,Payload)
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

%% What the control layer and the audio receiver read: every Device has the
%% same default rights; privileges are what Devices promise.
view(#{id := Id}=S) ->
    Defaults = defaults(),
    Promised = (ba_privileges:promised())#{Id => maps:get(held,S)},
    Privileges = maps:from_list([{D,maps:get(D,Promised,[])} || D <- lists:usort([Id|contacts(S)]++maps:keys(Promised))]),
    #{device_privileges => Privileges,local_permissions => maps:get(held,S),
      policy => #{session => maps:get(session,S),authority => maps:get(authority,S),
          revision => 1,invitation => maps:get(invitation,S),join => maps:get(join,S),
          members => #{},defaults => Defaults,removed => [],
          peers => maps:from_list([{D,Defaults} || D <- contacts(S)])},
      envelope => maps:get(envelope,S),reachable => reachable(S),routes => #{},until => infinity}.
%% The rights every member has.
defaults() -> [capabilities_read,stream_read,stream_subscribe].
publish(#{state := authorized}=S) ->
    ba_saved_sessions:observe(maps:get(session,S),ba_session_records:name(S),maps:get(encountered,S)),
    View = chat_view(S),
    notify({membership_authorized,View}),
    ba_gossip:view(View),
    ba_response_time:setting(ba_session_records:response_setting(S)),S;
publish(S) -> S.
chat_view(S) ->
    chat({participants,reachable(S)}),
    View = view(S),chat({session_privileges,maps:get(device_privileges,View)}),View.
chat(Event) -> case ba_session_scope:whereis(ba_chat) of undefined -> ok;Chat -> Chat ! Event,ok end.
notify(Event) -> case ba_session_scope:whereis(ba_session_control) of undefined -> ok;Pid -> Pid ! Event end.

%% ---- Neighbours --------------------------------------------------------------------------
%% Dark Sessions: the Devices shown are this one and the ones it has bumped
%% into. There is no Manager; nobody knows the rest.
known(#{id := Id}=S) -> [Id|lists:delete(Id,maps:get(encountered,S))].
reachable(#{reachable := R}) -> lists:usort(lists:append(maps:values(R))).
contacts(#{id := Id}=S) -> lists:delete(Id,lists:usort(maps:get(encountered,S)++reachable(S))).
grant_holder_present(#{id := Self}=S) ->
    lists:any(fun(Id) -> Id=:=Self orelse lists:member(Id,reachable(S)) end,ba_privileges:grant_holders(S)).
fresh(N) -> binary:encode_hex(crypto:strong_rand_bytes(N)).
now_ms() -> erlang:monotonic_time(millisecond).
format_status(Status) -> maps:map(fun(state,S) -> maps:with([id,session,state],S);(log,_) -> [];(_,_) -> redacted end,Status).
