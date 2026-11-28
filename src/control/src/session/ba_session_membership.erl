%% Session rights. There is no membership list: holding the link lets a Device
%% sign its own join certificate with the invitation key, and every request
%% carries it (ba_session_control_protocol). Nobody needs to know who else is in
%% the Session. Privileges are a signed, versioned statement that grant holders
%% change; it travels to the Devices it concerns and spreads on contact, the
%% newer side sharing it. The highest revision wins.
-module(ba_session_membership).
-behaviour(gen_server).
-export([set_response_time/1,adjust_response_time/1,response_setting/0,start_link/0,status/0,current/0,invite/1,grant/2,revoke/1,grant_privilege/2,take_privilege/2,decline_privilege/2,request_privilege/1,kick_everyone/0,rename/1,resend_chat/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,format_status/1]).
%% Executor of Session requests about rights and the board (ba_device_request).
-export([execute/3]).
-ifdef(TEST).
-export([order/3,follow/3]).
-endif.
-define(LOOKUP_MS,2000).
%% Devices this one has dealt with, most recent first.
-define(ENCOUNTERED,64).
%% Devices Reception reports reachable on the Session mailbox (a neighbour source).
-define(REACHABLE,32).
%% The Session's Response time, a signed Session setting like the name.
set_response_time(Selection) ->
    gen_server:call(ba_session_scope:ref(?MODULE),{response_time,#{<<"selection">> => Selection}}).
adjust_response_time(Ms) ->
    gen_server:cast(ba_session_scope:ref(?MODULE),{response_time,#{<<"response_ms">> => Ms}}).
response_setting() -> gen_server:call(ba_session_scope:ref(?MODULE),response_setting).
rename(Name) -> gen_server:call(ba_session_scope:ref(?MODULE),{rename,Name}).
request_privilege(Wire) -> gen_server:call(ba_session_scope:ref(?MODULE),{request_privilege,Wire}).
grant_privilege(Device,Wire) -> gen_server:call(ba_session_scope:ref(?MODULE),{change,grant,Device,Wire}).
take_privilege(Device,Wire) -> gen_server:call(ba_session_scope:ref(?MODULE),{change,take,Device,Wire}).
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
boot(#{mode := create,name := Name,desks := URLs} = Config,#{id := Id} = S) ->
    ok = ba_session_passport:urls(URLs),true = valid_name(Name),
    Nonce = maps:get(nonce,Config,fresh(16)),Session = ba_session_passport:session_id(Id,Nonce),
    case maps:find(session,Config) of {ok,Wanted} -> Session = Wanted;error -> ok end,
    I = #{<<"v">> => 1,<<"type">> => <<"invitation">>,<<"session">> => Session,<<"authority">> => Id,
          <<"nonce">> => Nonce,<<"secret">> => fresh(16),<<"desks">> => URLs,<<"name">> => Name},
    Started = start(ba_session_passport:link(I),I,maps:get(desk,Config,hd(URLs)),S),
    %% The link carries no name: sign the starting policy so joiners learn it.
    case maps:get(signed,Started) of
        undefined -> {ok,Signed} = update(fun(P) -> {ok,P} end,Started),Signed;
        _ -> Started
    end;
boot(#{mode := join,invitation := Link} = Config,S) ->
    {_,I} = ba_session_passport:parse_invitation(Link),
    start(Link,I,maps:get(desk,Config,hd(maps:get(<<"desks">>,I))),S);
boot(#{mode := resume},_S) ->
    error(ephemeral_sessions_cannot_be_resumed).
start(Link,I,Primary,S) ->
    Session = maps:get(<<"session">>,I),URLs = maps:get(<<"desks">>,I),true = lists:member(Primary,URLs),
    Secret = maps:get(<<"secret">>,I),
    {Invitation,InvitationKey} = ba_session_passport:invitation_key(Secret),
    Base = S#{envelope => ba_session_passport:envelope_key(Secret),invitation => Invitation,join => ba_session_passport:join(Session,maps:get(id,S),InvitationKey),link => Link,session => Session,authority => maps:get(<<"authority">>,I),secret => Secret,
        cap => ba_session_passport:mailbox(Secret),name => maps:get(<<"name">>,I),urls => URLs,primary => Primary,
        response_ms => ba_response_time:default(),response_auto => true,
        policy => ba_session_passport:genesis(I,defaults()),signed => undefined,signer => undefined,delegations => #{},
        reachable => #{},encountered => [],board => ba_session_board:new(),
        state => authorized,until => infinity,last_lookup => now_ms()-?LOOKUP_MS},
    Ready = restore(maps:get(Session,ba_device_store:load(saved_sessions,#{}),undefined),Base),
    ok = ba_session_desks:configure(Session,URLs,Primary,#{}),
    ok = ba_session_desks:advertise(maps:get(cap,Ready)),
    checkpoint(Ready),self_check(publish(Ready)).
%% This Device's own record: the policy it last accepted.
restore(#{signer := Signer,signed := Packet},S) ->
    try St = ba_session_passport:statement(Packet,Signer),
        true = same_session(maps:get(<<"policy">>,St),S),adopt(Signer,Packet,St,S)
    catch _:_ -> S end;
restore(_,S) -> S.

handle_call(status,_,#{policy := P}=S) ->
    {reply,#{id => maps:get(id,S),session => maps:get(session,S),privileges => local_privileges(S),grant_holders => holders(P),
        name => maps:get(name,S),owner => maps:get(authority,S),requests => open_requests(S),
        state => maps:get(state,S),grant_holder_present => grant_holder_present(S),epoch => null,
        revision => maps:get(<<"revision">>,P),members => known(S),participants => reachable(S),
        device_facts => maps:with(known(S),ba_session_gossip:values(<<"device">>)),
        membership => null,rejected => maps:get(rejected,S)},S};
handle_call(response_setting,_,S) -> {reply,response_setting(S),S};
handle_call(current,_,#{state := authorized} = S) -> {reply,{ok,view(S)},S};
handle_call(current,_,S) -> {reply,{error,maps:get(state,S)},S};
%% Every participant holds the same permanent link and may share it.
handle_call({invite,_},_,S) -> {reply,{ok,maps:get(link,S)},S};
%% Every Device is removed; anyone may rejoin with the invitation link.
handle_call(kick_everyone,_,#{state := authorized,policy := P}=S) ->
    case ba_session_privileges:has(kick_everyone,maps:get(id,S),P) of
        false -> {reply,{error,kick_everyone_privilege_required},S};
        true ->
            %% Sent before this Device's own Session stops with it.
            _=ba_session_gossip:request_now(contacts(S),#{<<"kind">> => <<"ended">>}),
            {reply,ok,S}
    end;
handle_call(kick_everyone,_,S) -> {reply,{error,kick_everyone_privilege_required},S};
%% Leaving changes no signed state: Reception drops this Device's advertisement.
handle_call({rename,Name},_,#{state := authorized,policy := P,id := Id}=S) ->
    case {valid_name(Name),grant_holder(S),ba_session_privileges:has(on_air,Id,P)} of
        {false,_,_} -> {reply,{error,invalid_session_name},S};
        {true,true,_} -> reply(change(fun(Q) -> {ok,Q} end,#{name => Name},S),S);
        {true,false,true} -> {reply,ask_holders(#{<<"kind">> => <<"rename_request">>,<<"name">> => Name},S),S};
        {true,false,false} -> {reply,{error,forbidden},S}
    end;
handle_call({response_time,Request},_,#{state := authorized,response_ms := Current,response_auto := Auto}=S) ->
    case response_change(Request,S) of
        {error,_}=Error -> {reply,Error,S};
        {Current,Auto} -> {reply,ok,S};
        {Ms,Automatic} ->
            case grant_holder(S) of
                true -> reply(change(fun(Q) -> {ok,Q} end,#{response_ms => Ms,response_auto => Automatic},S),S);
                false -> {reply,ask_holders(Request#{<<"kind">> => <<"response_request">>},S),S}
            end
    end;
%% Every privilege is requested. A grant holder's own request needs no one else;
%% anyone else posts a signed request on the board, which spreads by contact.
handle_call({request_privilege,Wire},From,#{id := Id}=S) ->
    case grant_holder(S) of
        true -> handle_call({change,grant,Id,Wire},From,S);
        false ->
            Entry = ba_session_board:request(maps:get(session,S),Id,maps:get(join,S),Wire,maps:get(private,S)),
            {Reply,Next} = post(Entry,S),
            chat({privilege_requested,Id,Wire}),
            {reply,Reply,Next}
    end;
%% A grant holder's decline is a signed board entry, so every copy closes it.
handle_call({decline,Device,Wire},_,S) ->
    case grant_holder(S) of
        true -> {reply,ok,answer(decline,Device,Wire,open_refs(Device,Wire,S),S)};
        false -> {reply,{error,grant_required},S}
    end;
handle_call({change,Op,Device,Wire},_,#{id := Id}=S) ->
    case grant_holder(S) of
        true ->
            case change(fun(P) -> case member(Device,P,S) of
                    {ok,Q} -> ba_session_privileges:change(Id,Device,Op,Wire,Q);
                    Error -> Error
                end end,#{},S) of
                %% Granting answers the open requests for it, on every copy.
                {ok,Next} when Op=:=grant -> {reply,ok,answer(granted,Device,Wire,open_refs(Device,Wire,S),Next)};
                {ok,Next} -> {reply,ok,Next};
                Error -> {reply,Error,S}
            end;
        %% Any Device may give up its own privilege; a grant holder applies it.
        false when Op=:=take,Device=:=Id -> {reply,ask_holders(#{<<"kind">> => <<"privilege_release">>,<<"privilege">> => Wire},S),S};
        false -> {reply,{error,grant_required},S}
    end;
handle_call({grant,Device,Permissions},_,S) ->
    Result = try
        true = grant_holder(S),ok = ba_session_passport:permissions(Permissions),
        change(fun(P) -> {ok,Q} = member(Device,P,S),Members = maps:get(<<"members">>,Q),
            {ok,Q#{<<"members">> := Members#{Device := #{<<"permissions">> => Permissions}}}} end,#{},S)
    catch exit:{membership_storage_failed,_} = Reason -> exit(Reason);
          _:_ -> {error,invalid_grant} end,
    case Result of {ok,Next} -> {reply,ok,Next};_ -> {reply,{error,invalid_grant},S} end;
handle_call({revoke,Device},_,#{id := Id,policy := Policy}=S) ->
    case {Device=/=Id andalso ba_hex:valid(Device,64),grant_holder(S),ba_session_privileges:has(kick_everyone,Id,Policy)} of
        {false,_,_} -> {reply,{error,invalid_revocation},S};
        {true,false,false} -> {reply,{error,kick_privilege_required},S};
        %% The same signed kick_everyone authorization can kick just one target.
        %% Do not require an Admin to be online for a live kick. Ask any present
        %% grant holder to drop its privileges too, without granting policy-signing
        %% or privilege-management powers to the kicker.
        {true,false,true} ->
            Direct=ba_session_control:session_request([Device],#{<<"kind">> => <<"ended">>}),
            Recorded=ask_holders(#{<<"kind">> => <<"remove_request">>,<<"device">> => Device},S),
            Result=case {Direct,Recorded} of {ok,_} -> ok;{_,ok} -> ok;_ -> Recorded end,
            {reply,Result,S};
        %% Kick is not Ban: the Device loses its privileges and is told it was
        %% kicked (the `ended` request), but may return through the invitation link.
        %% The policy's removed list is reserved for Ban.
        {true,true,_} ->
            _=ba_session_control:session_request([Device],#{<<"kind">> => <<"ended">>}),
            reply(change(fun(P) -> {ok,P#{<<"members">> := maps:remove(Device,maps:get(<<"members">>,P))}} end,#{},S),S)
    end;
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
%% The chat starts after this process and may miss the first publish.
handle_cast(resend_chat,#{state := authorized}=S) -> chat_view(S),{noreply,S};
handle_cast({response_time,Request},S) ->
    {reply,_,Next} = handle_call({response_time,Request},undefined,S),{noreply,Next};
%% A Session request already authenticated and authorized per request by the
%% control protocol (ba_device_request). This Device approves and executes it.
handle_cast({session_request,Peer,Payload},#{state := authorized}=S) ->
    try {noreply,session_request(Peer,Payload,S)}
    catch exit:{membership_storage_failed,_}=Reason -> exit(Reason);
          _:_ -> {noreply,S#{rejected := maps:get(rejected,S)+1}}
    end;
%% A Device this one dealt with. Statements and board entries reach it by
%% gossip (ba_session_gossip), like everything else between Devices.
handle_cast({encountered,Peer,_Revision},#{state := authorized}=S) ->
    Seen = lists:sublist([Peer|lists:delete(Peer,maps:get(encountered,S))],?ENCOUNTERED),
    {noreply,publish(S#{encountered := Seen})};
handle_cast(_,S) -> {noreply,S}.

handle_info(tick,S0) ->
    Now = now_ms(),
    S2 = case Now-maps:get(last_lookup,S0) >= ?LOOKUP_MS of
        true -> Sec = erlang:system_time(second),
            check_in(discover(S0#{board := ba_session_board:expire(maps:get(board,S0),Sec)}));
        false -> S0
    end,
    erlang:send_after(250,self(),tick),{noreply,S2};
handle_info({desk_event,_,connected},S) ->
    %% Do not wait for the next lookup after a Desk becomes usable.
    {noreply,discover(S)};
handle_info({desk_event,_,_},S) -> {noreply,S};
handle_info({lookup,URL,{ok,Owners}},#{id := Id,reachable := Reachable}=S) when is_list(Owners) ->
    Present = [O || O <- lists:usort(Owners),O=/=Id,ba_hex:valid(O,64),not lists:member(O,removed(S))],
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
        Self ! {lookup,URL,try ba_session_desks:lookup(URL,Cap) catch _:_ -> {error,unavailable} end}
    end) || URL <- URLs],
    S#{last_lookup := now_ms()};
discover(S) -> S#{last_lookup := now_ms()}.
%% Without a signed statement yet (just joined), introduce this Device to a
%% neighbour: the encounter makes the side with the newer statement share it,
%% and the request board syncs on the same contact.
check_in(#{state := authorized,signed := undefined}=S) ->
    case reachable(S) of
        [] -> ok;
        Neighbours -> ba_session_control:introduce(lists:nth(rand:uniform(length(Neighbours)),Neighbours))
    end,S;
check_in(S) -> S.
%% Execution of approved Session requests. Rights were checked by the control
%% protocol; only this Device's own ability to execute is checked here.
execute(Peer,Payload,_Context) -> gen_server:cast(ba_session_scope:ref(?MODULE),{session_request,Peer,Payload}).

%% Board entries from a neighbour: keep the valid new ones, act on them, and
%% pass them on to the other neighbours.
session_request(Peer,#{<<"kind">> := <<"board">>,<<"entries">> := Packets},S) ->
    {New,Board} = ba_session_board:merge(Packets,board_context(S),maps:get(board,S)),
    Next = lists:foldl(fun(Id,Acc) -> learned(element(1,maps:get(Id,Board)),Acc) end,S#{board := Board},New),
    _=Peer,Next;
session_request(Peer,#{<<"kind">> := <<"privilege_release">>,<<"privilege">> := Wire},S) ->
    true = grant_holder(S),
    {reply,_,Next} = handle_call({change,take,Peer,Wire},undefined,S),Next;
session_request(_,#{<<"kind">> := <<"response_request">>}=Request,S) ->
    true = grant_holder(S),
    {reply,_,Next} = handle_call({response_time,maps:remove(<<"kind">>,Request)},undefined,S),Next;
session_request(_,#{<<"kind">> := <<"rename_request">>,<<"name">> := Name},S) ->
    true = grant_holder(S),
    {reply,_,Next} = handle_call({rename,Name},undefined,S),Next;
session_request(Peer,#{<<"kind">> := <<"remove_request">>,<<"device">> := Device},S) ->
    true = grant_holder(S),true = Device=/=Peer,
    {reply,_,Next} = handle_call({revoke,Device},undefined,S),Next;
session_request(_,#{<<"kind">> := <<"ended">>},S) ->
    invalidate(),ba_session:ended(self()),S#{state := ended,until := 0};
session_request(Peer,#{<<"kind">> := <<"policy">>,<<"signer">> := Signer,<<"state">> := Packet},S) ->
    merge(Peer,#{<<"signer">> => Signer,<<"state">> => Packet},S).

%% Policy exchange. A statement is trusted when its signer holds `grant` in the
%% policy this Device already has, or when certificates lead from the creator
%% to the signer at a revision newer than this Device has seen.
merge(_,null,S) -> S;
merge(_Peer,State,#{policy := Cur}=S) ->
    try
        ba_session_passport:exact(State,[<<"signer">>,<<"state">>]),
        Signer = maps:get(<<"signer">>,State),Packet = maps:get(<<"state">>,State),
        St = ba_session_passport:statement(Packet,Signer),P = maps:get(<<"policy">>,St),
        %% The signer needs grant before its change, not after: a grant holder
        %% may sign the policy in which it gives up its own grant.
        true = same_session(P,S),CurRev = maps:get(<<"revision">>,Cur),
        true = ba_session_privileges:has(grant,Signer,Cur) orelse
               ba_session_passport:grant_revision(Signer,maps:get(authority,S),St) > CurRev,
        case order(maps:get(<<"revision">>,P),Packet,S) of
            newer -> reapply(self_check(publish(checkpoint(adopt(Signer,Packet,St,S)))));
            same -> S;
            older -> S
        end
    catch exit:{membership_storage_failed,_} = Reason -> exit(Reason);
          _:_ -> S#{rejected := maps:get(rejected,S)+1} end.
%% Equal revisions with different content resolve to the smaller statement hash,
%% so Devices that saw concurrent changes still converge on one policy.
order(Rev,Packet,#{policy := Cur,signed := Mine}) ->
    CurRev = maps:get(<<"revision">>,Cur),
    if Rev > CurRev -> newer;
       Rev < CurRev -> older;
       Packet =:= Mine -> same;
       Mine =:= undefined -> newer;
       true -> case crypto:hash(sha256,Packet) < crypto:hash(sha256,Mine) of true -> newer;false -> older end
    end.
adopt(Signer,Packet,St,S) ->
    P = maps:get(<<"policy">>,St),Removed = maps:get(<<"removed">>,P),
    (follow(Packet,St,S))#{policy := P,signed := Packet,signer := Signer,delegations := maps:get(<<"delegations">>,St),
       name := maps:get(<<"name">>,St),response_ms := maps:get(<<"response_ms">>,St,ba_response_time:default()),
       response_auto := maps:get(<<"response_auto">>,St,true),encountered := maps:get(encountered,S)--Removed,
       reachable := maps:map(fun(_,L) -> L--Removed end,maps:get(reachable,S))}.
response_setting(#{policy := P}=S) ->
    {maps:get(response_ms,S),maps:get(response_auto,S),maps:get(<<"revision">>,P),
        maps:get(state,S)=:=authorized andalso maps:get(signed,S)=/=undefined}.

response_change(#{<<"selection">> := Selection},#{policy := P,id := Id,response_ms := Current}=S) ->
    case grant_holder(S) orelse ba_session_privileges:has(on_air,Id,P) of
        false -> {error,forbidden};
        true ->
            case ba_response_time:valid_selection(Selection) of
                ok when Selection=:= <<"automatic">> -> {Current,true};
                ok -> {Selection,false};
                Error -> Error
            end
    end;
%% Recheck the signed mode here so an in-flight adjustment cannot unpin it.
response_change(#{<<"response_ms">> := _},#{response_ms := Current,response_auto := false}) ->
    {Current,false};
response_change(#{<<"response_ms">> := Ms},#{response_auto := true}) ->
    case ba_response_time:valid(Ms) of ok -> {Ms,true};Error -> Error end.
self_check(#{id := Id}=S) ->
    case lists:member(Id,removed(S)) of
        %% Stay visible as removed; control stops and nobody is contacted.
        true -> invalidate(),S#{state := revoked,until := 0};
        false -> S
    end.
%% A grant holder's change: next revision, certificates for its grant holders.
update(Change,#{policy := P0,id := Id,session := Session}=S) ->
    case Change(P0) of
        {ok,P1} ->
            Rev = maps:get(<<"revision">>,P0)+1,P = P1#{<<"revision">> := Rev},ok = ba_session_passport:policy(P),
            Creator = maps:get(authority,S),Old = maps:get(delegations,S),
            %% Certificates for every grant holder, and for this signer even when
            %% it gives up grant here, so a newcomer can still verify this change.
            Keep = maps:with([Id],Old),
            D = maps:merge(Keep,maps:from_list([{H,case maps:find(H,Old) of
                    {ok,Cert} -> Cert;
                    error -> sign(ba_session_passport:delegation(Session,Id,H,Rev),S)
                end} || H <- holders(P),H=/=Creator])),
            Parent = case maps:get(signed,S) of undefined -> null;Prev -> digest(Prev) end,
            St = #{<<"name">> => maps:get(name,S),<<"response_ms">> => maps:get(response_ms,S),
                <<"response_auto">> => maps:get(response_auto,S),<<"policy">> => P,<<"delegations">> => D,
                <<"parent">> => Parent},
            Next = checkpoint(adopt(Id,sign(St,S),St,S)),
            %% publish/1 promises the new statement; gossip spreads it.
            {ok,self_check(publish(Next))};
        Error -> Error
    end.
%% A change this Device makes to the Session's settings (Change on the
%% policy, Fields on the name or Response time): signed now, and remembered
%% with the statements that build on it, its line. A grant holder elsewhere
%% may sign a concurrent statement that does not build on it, and the newer or
%% tie-winning one is adopted everywhere; this Device then applies its change
%% again on top (reapply/1). A statement that undoes the change deliberately
%% builds on its line, so it is not reapplied.
change(Change,Fields,S0) ->
    case update(Change,maps:merge(S0,Fields)) of
        {ok,#{signed := Packet}=S} ->
            All = maps:get(own,S,[])++[#{change => Change,fields => Fields,line => [digest(Packet)]}],
            Own = lists:nthtail(max(0,length(All)-8),All),
            {ok,S#{own => Own}};
        Error -> Error
    end.
%% Each own change still in force gains the adopted statement when that builds
%% on its line; otherwise the change was lost.
follow(Packet,St,S) ->
    Parent = maps:get(<<"parent">>,St,null),Digest = digest(Packet),
    {Kept,Lost} = lists:partition(fun(#{line := L}) -> lists:member(Parent,L) orelse lists:member(Digest,L) end,
        maps:get(own,S,[])),
    S#{own => [O#{line := lists:sublist([Digest|L],16)} || #{line := L}=O <- Kept],lost => maps:get(lost,S,[])++Lost}.
reapply(#{lost := [_|_]=Lost}=S0) ->
    S = S0#{lost := []},
    Change = fun(P) -> {ok,lists:foldl(fun(#{change := C},Q) -> try C(Q) of {ok,Q1} -> Q1;_ -> Q catch _:_ -> Q end end,P,Lost)} end,
    Fields = lists:foldl(fun(#{fields := F},Acc) -> maps:merge(Acc,F) end,#{},Lost),
    {ok,P1} = Change(maps:get(policy,S)),
    Done = P1 =:= maps:get(policy,S) andalso maps:with(maps:keys(Fields),S) =:= Fields,
    case grant_holder(S) andalso not Done of
        false -> S;
        true -> case change(Change,Fields,S) of {ok,Next} -> Next;_ -> S end
    end;
reapply(S) -> S.
digest(Packet) -> binary:encode_hex(crypto:hash(sha256,Packet)).
member(Device,P,S) ->
    Members = maps:get(<<"members">>,P),
    case {maps:is_key(Device,Members),ba_hex:valid(Device,64),map_size(Members) < 16} of
        {true,_,_} -> {ok,P};
        {false,true,true} -> {ok,P#{<<"members">> := Members#{Device => #{<<"permissions">> => defaults()}},
                                    <<"removed">> := lists:delete(Device,removed(S))}};
        {false,false,_} -> {error,unknown_device};
        {false,true,false} -> {error,too_many_members}
    end.
reply({ok,Next},_) -> {reply,ok,Next};
reply(Error,S) -> {reply,Error,S}.

checkpoint(#{session := Session,link := Link,name := Name}=S) ->
    Saved = ba_device_store:load(saved_sessions,#{}),
    Record = case maps:get(signed,S) of
        undefined -> #{link => Link};
        Packet -> #{link => Link,signed => Packet,signer => maps:get(signer,S)}
    end,
    Kept = maps:from_list(lists:sublist(lists:reverse(lists:keysort(2,
        [{K,maps:get(at,V,0)} || {K,V} <- maps:to_list(maps:remove(Session,Saved))])),31)),
    ok = save(saved_sessions,(maps:with(maps:keys(Kept),Saved))#{Session => Record#{at => erlang:system_time(second)}}),
    ba_session:remember(self(),#{name => Name,session => Session,config => #{mode => join,invitation => Link}}),S.
save(Name,Data) ->
    try ba_device_store:save(Name,Data)
    catch _:_ -> exit({membership_storage_failed,Name}) end.

%% What the control layer checks each request against, and the Devices this
%% one can address (peers: neighbours and Devices it dealt with).
view(#{id := Id,policy := P}=S) ->
    Rights = fun(L) -> lists:usort([ba_session_passport:permission(X) || X <- L]) end,
    Members = maps:map(fun(_,#{<<"permissions">> := L}) -> Rights(L) end,maps:get(<<"members">>,P)),
    Privileges = maps:map(fun(D,_) -> permissions(D,P) end,maps:merge(maps:get(<<"members">>,P),maps:from_list([{D,x} || D <- [Id|contacts(S)]]))),
    #{device_privileges => Privileges,local_permissions => permissions(Id,P),
      policy => #{session => maps:get(session,S),authority => maps:get(authority,S),
          revision => maps:get(<<"revision">>,P)+1,invitation => maps:get(invitation,S),join => maps:get(join,S),
          members => maps:remove(Id,Members),defaults => Rights(defaults()),removed => removed(S),
          peers => maps:from_list([{D,Rights(permissions(D,P))} || D <- contacts(S)])},
      envelope => maps:get(envelope,S),reachable => reachable(S),routes => #{},until => infinity}.
permissions(Id,#{<<"members">> := Members}) ->
    case maps:find(Id,Members) of {ok,#{<<"permissions">> := Perms}} -> Perms;error -> defaults() end.
%% What a Session member may ask of another without a privilege.
defaults() -> [<<"capabilities_read">>,<<"stream_read">>,<<"stream_subscribe">>].
publish(#{state := authorized}=S) ->
    ba_contacts:observe(maps:get(session,S),maps:get(name,S),maps:get(encountered,S)),
    View = chat_view(S),
    notify({membership_authorized,View}),
    ba_session_gossip:view(View),
    %% This Device's promise: the newest signed statement it holds, so any
    %% Device that holds one can hand it on (an unchanged one sends nothing).
    case policy_state(S) of null -> ok;State -> ba_session_gossip:promise(<<"policy">>,State) end,
    ba_response_time:setting(response_setting(S)),S;
publish(S) -> S.
chat_view(S) ->
    chat({participants,reachable(S)}),
    View = view(S),chat({session_privileges,maps:get(device_privileges,View)}),View.
resend_chat() -> gen_server:cast(ba_session_scope:ref(?MODULE),resend_chat).
chat(Event) -> case ba_session_scope:whereis(ba_session_chat) of undefined -> ok;Chat -> Chat ! Event,ok end.
invalidate() -> notify(membership_invalidated).
notify(Event) -> case ba_session_scope:whereis(ba_session_control) of undefined -> ok;Pid -> Pid ! Event end.
sign(B,S) -> ba_session_passport:sign(B,maps:get(private,S)).
policy_state(#{signed := undefined}) -> null;
policy_state(#{signed := Packet,signer := Signer}) -> #{<<"signer">> => Signer,<<"state">> => Packet}.
same_session(P,S) ->
    maps:get(<<"session">>,P)=:=maps:get(session,S) andalso maps:get(<<"authority">>,P)=:=maps:get(authority,S).
removed(#{policy := P}) -> maps:get(<<"removed">>,P).
%% Dark Sessions: the Devices shown are this one and the ones it has bumped
%% into. There is no Manager; nobody knows the rest.
known(#{id := Id}=S) -> [Id|lists:delete(Id,maps:get(encountered,S))].
reachable(#{reachable := R}) -> lists:usort(lists:append(maps:values(R))).
contacts(#{id := Id}=S) -> lists:delete(Id,lists:usort(maps:get(encountered,S)++reachable(S))).
grant_holder(#{id := Id,policy := P,state := authorized}) -> ba_session_privileges:has(grant,Id,P);
grant_holder(_) -> false.
grant_holder_present(#{policy := P,id := Self}=S) ->
    lists:any(fun(Id) -> Id=:=Self orelse lists:member(Id,reachable(S)) end,holders(P)).
fresh(N) -> binary:encode_hex(crypto:strong_rand_bytes(N)).
now_ms() -> erlang:monotonic_time(millisecond).
format_status(Status) -> maps:map(fun(state,S) -> maps:with([id,session,state],S);(log,_) -> [];(_,_) -> redacted end,Status).

holders(P) -> ba_session_privileges:holders(grant,P).
local_privileges(#{policy := P,id := Id}) -> ba_session_privileges:names(permissions(Id,P)).
%% Open requests for a Device and privilege, judged before any change.
open_refs(Device,Wire,#{policy := P}=S) -> ba_session_board:open_ids(maps:get(board,S),P,Device,Wire).
%% Answers requests with signed entries (decline or granted) and gossips them.
answer(How,Device,Wire,Refs,#{id := Id}=S) ->
    Entries = [ba_session_board:How(maps:get(session,S),Id,Ref,Device,Wire,maps:get(private,S)) || Ref <- Refs],
    lists:foldl(fun(E,Acc) -> {_,Next} = post(E,Acc),Next end,S,Entries).
%% Open requests from this Device's copy of the board.
open_requests(#{policy := P}=S) ->
    maps:map(fun(_,Wires) -> ba_session_privileges:names(Wires) end,ba_session_board:open(maps:get(board,S),P)).
board_context(#{policy := P}=S) -> #{session => maps:get(session,S),invitation => maps:get(invitation,S),policy => P}.
%% Adds this Device's own entry and gossips it to its neighbours.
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
%% decides it by its own answer for such requests: Always grants, No declines
%% (a signed entry, so other copies close too), Ask leaves it open.
learned(#{<<"kind">> := <<"request">>,<<"id">> := Ref,<<"device">> := Device,<<"privilege">> := Wire},#{id := Id}=S) ->
    chat({privilege_requested,Device,Wire}),
    case grant_holder(S) of
        false -> S;
        true ->
            Answer = case Wire=:=ba_session_privileges:wire(on_air) of true -> on_air_requests;false -> moderator_requests end,
            case ba_device_request:approve(Answer,Device) of
                ok -> {reply,_,Next} = handle_call({change,grant,Device,Wire},undefined,S),Next;
                {error,waiting_for_approval} -> S;
                {error,_} ->
                    {_,Next} = post(ba_session_board:decline(maps:get(session,S),Id,Ref,Device,Wire,maps:get(private,S)),S),Next
            end
    end;
learned(_,S) -> S.
%% Signed per request; each present grant holder decides it. ok is local
%% acceptance, not remote receipt.
ask_holders(Payload,#{policy := P}=S) ->
    case [Id || Id <- holders(P),lists:member(Id,contacts(S))] of
        [] -> {error,grant_holder_unavailable};
        Holders -> ba_session_control:session_request(Holders,Payload)
    end.
valid_name(Name) -> is_binary(Name) andalso byte_size(Name)>0 andalso byte_size(Name)=<128 andalso is_list(unicode:characters_to_list(Name)).
