%% Session membership (PLAN 4d). The invitation is the boundary: holding the
%% link lets a Device sign its own join certificate with the invitation key,
%% and every record and request carries it. There is no membership list and no
%% signed policy. Privileges are conventions: a Device asks for one on the
%% request board, a Device holding `grant` gives it with a request, and the
%% Device then promises what it holds (gossip topic `privileges`). Nobody
%% checks another Device's privileges. The Session name and Response time are
%% Session records a grant holder writes; the newest revision stands.
-module(ba_session_membership).
-behaviour(gen_server).
-export([set_response_time/1,adjust_response_time/1,response_setting/0,start_link/0,status/0,current/0,invite/1,grant/2,revoke/1,grant_privilege/2,take_privilege/2,decline_privilege/2,request_privilege/1,kick_everyone/0,rename/1,resend_chat/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,format_status/1]).
%% Executor of Session requests about privileges and the board (ba_device_request).
-export([execute/3]).
-define(LOOKUP_MS,2000).
%% Devices this one has dealt with, most recent first.
-define(ENCOUNTERED,64).
%% Devices Reception reports reachable on the Session mailbox (a neighbour source).
-define(REACHABLE,32).
set_response_time(Selection) ->
    gen_server:call(ba_session_scope:ref(?MODULE),{response_time,#{<<"selection">> => Selection}}).
adjust_response_time(Ms) ->
    gen_server:cast(ba_session_scope:ref(?MODULE),{response_time,#{<<"response_ms">> => Ms}}).
response_setting() -> gen_server:call(ba_session_scope:ref(?MODULE),response_setting).
rename(Name) -> gen_server:call(ba_session_scope:ref(?MODULE),{rename,Name}).
request_privilege(Wire) -> gen_server:call(ba_session_scope:ref(?MODULE),{request_privilege,Wire}).
grant_privilege(Device,Wire) -> gen_server:call(ba_session_scope:ref(?MODULE),{change,true,Device,Wire}).
take_privilege(Device,Wire) -> gen_server:call(ba_session_scope:ref(?MODULE),{change,false,Device,Wire}).
kick_everyone() -> gen_server:call(ba_session_scope:ref(?MODULE),kick_everyone).
decline_privilege(Device,Wire) -> gen_server:call(ba_session_scope:ref(?MODULE),{decline,Device,Wire}).
start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).
status() -> gen_server:call(ba_session_scope:ref(?MODULE),status).
current() -> gen_server:call(ba_session_scope:ref(?MODULE),current).
invite(TTL) -> gen_server:call(ba_session_scope:ref(?MODULE),{invite,TTL}).
grant(Device,Permissions) -> gen_server:call(ba_session_scope:ref(?MODULE),{grant,Device,Permissions}).
revoke(Device) -> gen_server:call(ba_session_scope:ref(?MODULE),{revoke,Device}).

init([]) ->
    {Pub,Private} = ba_device_store:identity(),Id = binary:encode_hex(Pub),
    {ok,Config} = ba_session_scope:get_env(session_membership),
    S = boot(Config,#{id => Id,private => Private,rejected => 0}),
    erlang:send_after(250,self(),tick),{ok,S}.
%% Creating writes the permanent link; the creator then participates like anyone.
boot(#{mode := create,name := Name,receptions := URLs} = Config,#{id := Id} = S) ->
    ok = ba_session_passport:urls(URLs),true = valid_name(Name),
    Nonce = maps:get(nonce,Config,fresh(16)),Session = ba_session_passport:session_id(Id,Nonce),
    case maps:find(session,Config) of {ok,Wanted} -> Session = Wanted;error -> ok end,
    I = #{<<"v">> => 1,<<"type">> => <<"invitation">>,<<"session">> => Session,<<"authority">> => Id,
          <<"nonce">> => Nonce,<<"secret">> => fresh(16),<<"receptions">> => URLs,<<"name">> => Name},
    %% The link carries no name: joiners learn it from this record.
    Started=start(ba_session_passport:link(I),I,maps:get(reception,Config,hd(URLs)),S),
    publish(write(<<"session_name">>,#{<<"name">> => Name},Started));
boot(#{mode := join,invitation := Link} = Config,S) ->
    {_,I} = ba_session_passport:parse_invitation(Link),
    start(Link,I,maps:get(reception,Config,hd(maps:get(<<"receptions">>,I))),S);
boot(#{mode := resume},_S) ->
    error(ephemeral_sessions_cannot_be_resumed).
start(Link,I,Primary,#{id := Id}=S) ->
    Session = maps:get(<<"session">>,I),URLs = maps:get(<<"receptions">>,I),true = lists:member(Primary,URLs),
    Secret = maps:get(<<"secret">>,I),Creator = maps:get(<<"authority">>,I),
    {Invitation,InvitationKey} = ba_session_passport:invitation_key(Secret),
    %% Privileges survive Leave and restarts: this Device's saved promise. The
    %% creator holds every privilege until it gives one up. The name it last
    %% knew stands until gossip brings the Session's record.
    Saved = maps:get(Session,ba_device_store:load(saved_sessions,#{}),#{}),
    Held = case Saved of
        #{held := H} -> H;
        _ when Id=:=Creator -> ba_session_privileges:creator();
        _ -> []
    end,
    Ready = S#{envelope => ba_session_passport:envelope_key(Secret),invitation => Invitation,
        join => ba_session_passport:join(Session,Id,InvitationKey),link => Link,session => Session,authority => Creator,
        cap => ba_session_passport:mailbox(Secret),name => maps:get(name,Saved,maps:get(<<"name">>,I)),urls => URLs,primary => Primary,
        held => Held,settings => #{},reachable => #{},encountered => [],board => ba_session_board:new(),
        state => authorized,until => infinity,last_lookup => now_ms()-?LOOKUP_MS},
    ok = ba_reception:configure(Session,URLs,Primary,#{}),
    ok = ba_reception:advertise(maps:get(cap,Ready)),
    publish(checkpoint(promise_held(Ready))).

handle_call(status,_,S) ->
    {reply,#{id => maps:get(id,S),session => maps:get(session,S),privileges => ba_session_privileges:names(maps:get(held,S)),
        grant_holders => holders(S),name => name(S),owner => maps:get(authority,S),requests => open_requests(S),
        state => maps:get(state,S),grant_holder_present => grant_holder_present(S),
        members => known(S),participants => reachable(S),
        device_facts => maps:with(known(S),ba_session_gossip:values(<<"device">>)),
        rejected => maps:get(rejected,S)},S};
handle_call(response_setting,_,S) -> {reply,response_setting(S),S};
handle_call(current,_,#{state := authorized} = S) -> {reply,{ok,view(S)},S};
handle_call(current,_,S) -> {reply,{error,maps:get(state,S)},S};
%% Every participant holds the same permanent link and may share it.
handle_call({invite,_},_,S) -> {reply,{ok,maps:get(link,S)},S};
%% Every other Device is asked to leave; anyone may rejoin with the link.
handle_call(kick_everyone,_,#{state := authorized}=S) ->
    case holds(kick_everyone,S) of
        false -> {reply,{error,kick_everyone_privilege_required},S};
        true ->
            %% Sent before this Device's own Session stops with it.
            _=ba_session_gossip:request_now(contacts(S),#{<<"kind">> => <<"ended">>}),
            {reply,ok,S}
    end;
handle_call(kick_everyone,_,S) -> {reply,{error,kick_everyone_privilege_required},S};
handle_call({rename,Name},_,#{state := authorized}=S) ->
    case {valid_name(Name),holds(grant,S),holds(on_air,S)} of
        {false,_,_} -> {reply,{error,invalid_session_name},S};
        {true,true,_} -> {reply,ok,publish(checkpoint(write(<<"session_name">>,#{<<"name">> => Name},S)))};
        {true,false,true} -> {reply,ask_holders(#{<<"kind">> => <<"rename_request">>,<<"name">> => Name},S),S};
        {true,false,false} -> {reply,{error,forbidden},S}
    end;
handle_call({response_time,Request},_,#{state := authorized}=S) ->
    {Current,Auto,_,_} = response_setting(S),
    case response_change(Request,S) of
        {error,_}=Error -> {reply,Error,S};
        {Current,Auto} -> {reply,ok,S};
        {Ms,Automatic} ->
            case holds(grant,S) of
                true ->
                    Next=write(<<"response_setting">>,#{<<"response_ms">> => Ms,<<"automatic">> => Automatic},S),
                    ba_response_time:setting(response_setting(Next)),
                    {reply,ok,Next};
                false -> {reply,ask_holders(Request#{<<"kind">> => <<"response_request">>},S),S}
            end
    end;
%% Every privilege is requested. A grant holder's own request needs no one else;
%% anyone else posts a signed request on the board, which spreads by gossip.
handle_call({request_privilege,Wire},_,#{id := Id}=S) ->
    case holds(grant,S) of
        true -> {reply,ok,set_held(Wire,true,S)};
        false ->
            Entry = ba_session_board:request(maps:get(session,S),Id,maps:get(join,S),Wire,maps:get(private,S)),
            {Reply,Next} = post(Entry,S),
            chat({privilege_requested,Id,Wire}),
            {reply,Reply,Next}
    end;
%% A grant holder's decline is a signed board entry, so every copy closes it.
handle_call({decline,Device,Wire},_,S) ->
    case holds(grant,S) of
        true -> {reply,ok,answer(decline,Device,Wire,S)};
        false -> {reply,{error,grant_required},S}
    end;
%% A grant holder gives or takes a privilege with a request the Device
%% follows; any Device may give up its own.
handle_call({change,Held,Device,Wire},_,#{id := Id}=S) ->
    case {Device=:=Id,holds(grant,S)} of
        {true,Grant} when Grant;not Held -> {reply,ok,set_held(Wire,Held,S)};
        {false,true} ->
            case ba_hex:valid(Device,64) of
                %% Giving answers the open requests for it, on every copy.
                true ->
                    Reply = ba_session_control:session_request([Device],privilege(Wire,Held)),
                    {reply,Reply,case Held of true -> answer(granted,Device,Wire,S);false -> S end};
                false -> {reply,{error,unknown_device},S}
            end;
        _ -> {reply,{error,grant_required},S}
    end;
%% Sets a Device's privileges to exactly those listed (other rights are ignored).
handle_call({grant,Device,Permissions},From,S) ->
    case holds(grant,S) andalso is_list(Permissions) of
        false -> {reply,{error,invalid_grant},S};
        true ->
            Current = case Device=:=maps:get(id,S) of true -> maps:get(held,S);false -> ba_session_privileges:promised(Device) end,
            lists:foldl(fun(W,{reply,_,Acc}) ->
                case lists:member(W,Permissions)=:=lists:member(W,Current) of
                    true -> {reply,ok,Acc};
                    false -> handle_call({change,lists:member(W,Permissions),Device,W},From,Acc)
                end
            end,{reply,ok,S},ba_session_privileges:creator())
    end;
%% A kick asks the Device to leave; it may return through the invitation link.
handle_call({revoke,Device},_,#{id := Id}=S) ->
    case {Device=/=Id andalso ba_hex:valid(Device,64),holds(grant,S) orelse holds(kick_everyone,S)} of
        {false,_} -> {reply,{error,invalid_revocation},S};
        {true,false} -> {reply,{error,kick_privilege_required},S};
        {true,true} -> {reply,ba_session_control:session_request([Device],#{<<"kind">> => <<"ended">>}),S}
    end;
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
%% The chat starts after this process and may miss the first publish.
handle_cast(resend_chat,#{state := authorized}=S) -> chat_view(S),{noreply,S};
handle_cast({response_time,Request},S) ->
    {reply,_,Next} = handle_call({response_time,Request},undefined,S),{noreply,Next};
%% A Session request addressed to this Device (ba_device_request): followed.
handle_cast({session_request,Peer,Payload},#{state := authorized}=S) ->
    try {noreply,session_request(Peer,Payload,S)}
    catch exit:{membership_storage_failed,_}=Reason -> exit(Reason);
          _:_ -> {noreply,S#{rejected := maps:get(rejected,S)+1}}
    end;
%% Gossip started after this process (or again): what this Device promised
%% and wrote before is made now (gossip sends nothing for an unchanged record).
handle_cast(gossip_started,#{state := authorized,settings := Settings}=S) ->
    promise_held(S),
    maps:foreach(fun(Topic,{_,Value}) -> ba_session_gossip:observe(session,Topic,Value) end,Settings),
    {noreply,publish(S)};
%% Another Device's privileges or a Session setting changed (gossip).
%% A newly learned Session name is saved, for the next start.
handle_cast(gossip_changed,#{state := authorized}=S) ->
    {noreply,publish(case name(S)=:=maps:get(named,S,undefined) of true -> S;false -> checkpoint(S) end)};
%% A Device this one dealt with: board entries and privileges reach it by gossip.
handle_cast({encountered,Peer,_Revision},#{state := authorized}=S) ->
    Seen = lists:sublist([Peer|lists:delete(Peer,maps:get(encountered,S))],?ENCOUNTERED),
    {noreply,publish(S#{encountered := Seen})};
handle_cast(_,S) -> {noreply,S}.

handle_info(tick,S0) ->
    Now = now_ms(),
    S2 = case Now-maps:get(last_lookup,S0) >= ?LOOKUP_MS of
        true -> Sec = erlang:system_time(second),
            discover(S0#{board := ba_session_board:expire(maps:get(board,S0),Sec)});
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
execute(Peer,Payload,_Context) -> gen_server:cast(ba_session_scope:ref(?MODULE),{session_request,Peer,Payload}).

%% Board entries from gossip: keep the valid new ones and act on them.
session_request(_,#{<<"kind">> := <<"board">>,<<"entries">> := Packets},S) ->
    {New,Board} = ba_session_board:merge(Packets,board_context(S),maps:get(board,S)),
    lists:foldl(fun(Id,Acc) -> learned(element(1,maps:get(Id,Board)),Acc) end,S#{board := Board},New);
%% A grant holder gave or took one of this Device's privileges.
session_request(_,#{<<"kind">> := <<"privilege">>,<<"privilege">> := Wire,<<"held">> := Held},S) ->
    set_held(Wire,Held,S);
session_request(_,#{<<"kind">> := <<"response_request">>}=Request,S) ->
    true = holds(grant,S),
    {reply,_,Next} = handle_call({response_time,maps:remove(<<"kind">>,Request)},undefined,S),Next;
session_request(_,#{<<"kind">> := <<"rename_request">>,<<"name">> := Name},S) ->
    true = holds(grant,S),
    {reply,_,Next} = handle_call({rename,Name},undefined,S),Next;
%% Kicked: this Device leaves and gives up its privileges; it may rejoin.
session_request(_,#{<<"kind">> := <<"ended">>},S0) ->
    S = promise_held(checkpoint(S0#{held := []})),
    invalidate(),ba_session:ended(self()),S#{state := ended,until := 0}.

%% ---- This Device's privileges -------------------------------------------------------
set_held(Wire,Held,#{held := Old}=S) ->
    New = case Held of true -> lists:usort([Wire|Old]);false -> lists:delete(Wire,Old) end,
    case New=:=Old of
        true -> S;
        false -> publish(checkpoint(promise_held(S#{held := New})))
    end.
%% Only a Device that holds, or held, a privilege promises: the many with none
%% make no record. Giving up the last one is promised, replacing the old one.
promise_held(#{id := Id,held := Held}=S) ->
    case Held=/=[] orelse maps:is_key(Id,ba_session_gossip:values(<<"privileges">>)) of
        true -> ba_session_gossip:promise(<<"privileges">>,#{<<"held">> => Held});
        false -> ok
    end,S.
holds(Privilege,#{state := authorized,held := Held}) -> ba_session_privileges:has(Privilege,Held);
holds(_,_) -> false.
privilege(Wire,Held) -> #{<<"kind">> => <<"privilege">>,<<"privilege">> => Wire,<<"held">> => Held}.

%% ---- Session settings -----------------------------------------------------------------
%% A grant holder writes a setting as a Session record. Gossip stores it a
%% moment later, so this Device reads its own latest write until gossip holds
%% that revision or a newer one from anyone.
write(Topic,Value,#{settings := Settings}=S) ->
    ba_session_gossip:observe(session,Topic,Value),
    S#{settings := Settings#{Topic => {erlang:system_time(millisecond),Value}}}.
setting(Topic,#{session := Session,settings := Settings}) ->
    case {ba_session_gossip:newest(Session,Topic),maps:find(Topic,Settings)} of
        {#{revision := Rev,value := V},{ok,{At,_}}} when Rev>=At -> {Rev,V};
        {_,{ok,Own}} -> Own;
        {#{revision := Rev,value := V},error} -> {Rev,V};
        {undefined,error} -> undefined
    end.
%% The newest name record, else the name last known (or the link's).
name(#{name := Name}=S) ->
    case setting(<<"session_name">>,S) of {_,#{<<"name">> := N}} -> N;undefined -> Name end.
%% {Ms, Automatic, Revision, Ready}, from the newest record.
response_setting(#{state := State}=S) ->
    case setting(<<"response_setting">>,S) of
        {Rev,#{<<"response_ms">> := Ms,<<"automatic">> := Auto}} -> {Ms,Auto,Rev,State=:=authorized};
        undefined -> {ba_response_time:default(),true,0,State=:=authorized}
    end.
response_change(#{<<"selection">> := Selection},S) ->
    {Current,_,_,_} = response_setting(S),
    case holds(grant,S) orelse holds(on_air,S) of
        false -> {error,forbidden};
        true ->
            case ba_response_time:valid_selection(Selection) of
                ok when Selection=:= <<"automatic">> -> {Current,true};
                ok -> {Selection,false};
                Error -> Error
            end
    end;
%% Recheck the mode here so an in-flight adjustment cannot unpin it.
response_change(#{<<"response_ms">> := Ms},S) ->
    case response_setting(S) of
        {Current,false,_,_} -> {Current,false};
        _ -> case ba_response_time:valid(Ms) of ok -> {Ms,true};Error -> Error end
    end.

checkpoint(#{session := Session,link := Link,held := Held}=S) ->
    Saved = ba_device_store:load(saved_sessions,#{}),
    Kept = maps:from_list(lists:sublist(lists:reverse(lists:keysort(2,
        [{K,maps:get(at,V,0)} || {K,V} <- maps:to_list(maps:remove(Session,Saved))])),31)),
    Name = name(S),
    ok = save(saved_sessions,(maps:with(maps:keys(Kept),Saved))#{Session => #{link => Link,held => Held,name => Name,at => erlang:system_time(second)}}),
    ba_session:remember(self(),#{name => Name,session => Session,config => #{mode => join,invitation => Link}}),S#{named => Name}.
save(Name,Data) ->
    try ba_device_store:save(Name,Data)
    catch _:_ -> exit({membership_storage_failed,Name}) end.

%% What the control layer and the audio receiver read: every Device has the
%% same default rights; privileges are what Devices promise.
view(#{id := Id}=S) ->
    Defaults = lists:usort([ba_session_passport:permission(X) || X <- defaults()]),
    Promised = (ba_session_privileges:promised())#{Id => maps:get(held,S)},
    Privileges = maps:from_list([{D,maps:get(D,Promised,[])} || D <- lists:usort([Id|contacts(S)]++maps:keys(Promised))]),
    #{device_privileges => Privileges,local_permissions => maps:get(held,S),
      policy => #{session => maps:get(session,S),authority => maps:get(authority,S),
          revision => 1,invitation => maps:get(invitation,S),join => maps:get(join,S),
          members => #{},defaults => Defaults,removed => [],
          peers => maps:from_list([{D,Defaults} || D <- contacts(S)])},
      envelope => maps:get(envelope,S),reachable => reachable(S),routes => #{},until => infinity}.
%% What a Session member may ask of another.
defaults() -> [<<"capabilities_read">>,<<"stream_read">>,<<"stream_subscribe">>].
publish(#{state := authorized}=S) ->
    ba_contacts:observe(maps:get(session,S),name(S),maps:get(encountered,S)),
    View = chat_view(S),
    notify({membership_authorized,View}),
    ba_session_gossip:view(View),
    ba_response_time:setting(response_setting(S)),S;
publish(S) -> S.
chat_view(S) ->
    chat({participants,reachable(S)}),
    View = view(S),chat({session_privileges,maps:get(device_privileges,View)}),View.
resend_chat() -> gen_server:cast(ba_session_scope:ref(?MODULE),resend_chat).
chat(Event) -> case ba_session_scope:whereis(ba_session_chat) of undefined -> ok;Chat -> Chat ! Event,ok end.
invalidate() -> notify(membership_invalidated).
notify(Event) -> case ba_session_scope:whereis(ba_session_control) of undefined -> ok;Pid -> Pid ! Event end.
%% Dark Sessions: the Devices shown are this one and the ones it has bumped
%% into. There is no Manager; nobody knows the rest.
known(#{id := Id}=S) -> [Id|lists:delete(Id,maps:get(encountered,S))].
reachable(#{reachable := R}) -> lists:usort(lists:append(maps:values(R))).
contacts(#{id := Id}=S) -> lists:delete(Id,lists:usort(maps:get(encountered,S)++reachable(S))).
%% Grant holders: those that promise grant, and this Device by what it holds.
holders(#{id := Id}=S) ->
    lists:usort([Id || holds(grant,S)]++[D || D <- ba_session_privileges:holders(grant),D=/=Id]).
grant_holder_present(#{id := Self}=S) ->
    lists:any(fun(Id) -> Id=:=Self orelse lists:member(Id,reachable(S)) end,holders(S)).
fresh(N) -> binary:encode_hex(crypto:strong_rand_bytes(N)).
now_ms() -> erlang:monotonic_time(millisecond).
format_status(Status) -> maps:map(fun(state,S) -> maps:with([id,session,state],S);(log,_) -> [];(_,_) -> redacted end,Status).

%% ---- Request board -------------------------------------------------------------------
%% Every Device's promised privileges, with this Device's own as it holds them.
held_all(#{id := Id,held := Held}) -> (ba_session_privileges:promised())#{Id => Held}.
%% Answers the open requests for a Device and privilege with signed entries
%% (decline or granted), so they close on every copy for good.
answer(How,Device,Wire,#{id := Id}=S) ->
    Refs = ba_session_board:open_ids(maps:get(board,S),held_all(S),Device,Wire),
    Entries = [ba_session_board:How(maps:get(session,S),Id,Ref,Device,Wire,maps:get(private,S)) || Ref <- Refs],
    lists:foldl(fun(E,Acc) -> {_,Next} = post(E,Acc),Next end,S,Entries).
%% Open requests from this Device's copy of the board.
open_requests(S) ->
    maps:map(fun(_,Wires) -> ba_session_privileges:names(Wires) end,ba_session_board:open(maps:get(board,S),held_all(S))).
board_context(S) -> #{session => maps:get(session,S),invitation => maps:get(invitation,S)}.
%% A board entry this Device wrote: kept, and gossiped as its record.
post({Id,Packet},S) ->
    {_,Board} = ba_session_board:merge(#{Id => Packet},board_context(S),maps:get(board,S)),
    Next = S#{board := Board},
    ba_session_gossip:observe(session,<<"board:",Id/binary>>,#{<<"entry">> => Packet}),
    case contacts(Next) of
        [] -> {{error,grant_holder_unavailable},Next};
        _ -> {ok,Next}
    end.
%% A newly learned entry. Everyone sees a request in chat; a grant holder
%% decides it by its own answer for such requests: Always gives the privilege,
%% No declines (a signed entry, so other copies close too), Ask leaves it open.
learned(#{<<"kind">> := <<"request">>,<<"device">> := Device,<<"privilege">> := Wire},S) ->
    chat({privilege_requested,Device,Wire}),
    case holds(grant,S) of
        false -> S;
        true ->
            Answer = case Wire=:=ba_session_privileges:wire(on_air) of true -> on_air_requests;false -> moderator_requests end,
            case ba_device_request:approve(Answer,Device) of
                ok -> {reply,_,Next} = handle_call({change,true,Device,Wire},undefined,S),Next;
                {error,waiting_for_approval} -> S;
                {error,_} -> answer(decline,Device,Wire,S)
            end
    end;
learned(_,S) -> S.
%% Sent to each grant holder in contact; each decides it. ok is local
%% acceptance, not remote receipt.
ask_holders(Payload,#{id := Id}=S) ->
    case [H || H <- holders(S),H=/=Id,lists:member(H,contacts(S))] of
        [] -> {error,grant_holder_unavailable};
        Holders -> ba_session_control:session_request(Holders,Payload)
    end.
valid_name(Name) -> is_binary(Name) andalso byte_size(Name)>0 andalso byte_size(Name)=<128 andalso is_list(unicode:characters_to_list(Name)).
