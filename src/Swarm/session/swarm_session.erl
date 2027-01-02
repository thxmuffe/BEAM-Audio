%% This Device in one Session (PLAN 4d): the context its invitation link gives
%% it. The invitation is the boundary: holding the link lets a Device derive
%% the keys, sign its own join certificate and open the Session's Reception
%% mailbox; every record and request carries the certificate. There is no
%% membership list and no signed policy. This one process owns the state;
%% privileges are in swarm_privileges, the Session's name in
%% swarm_session_records. Wishes, answers and bans arrive as gossip (swarm_gossip
%% deliver/1); nothing here waits for another Device.
-module(swarm_session).
-behaviour(gen_server).
-export([start_link/0,status/0,published_status/0,published_privileges/0,current/0,membership_view/0,invite/1,ban/2,forget/1,avoid/2,neighbourhoods/0,set_neighbourhoods/1,resend_chat/0,media_connected/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,format_status/1]).
%% Shared Session view and persistence, called within this process.
-export([changed/1,publish/1]).
start_link() -> gen_server:start_link(swarm_session_scope:registration(?MODULE),?MODULE,[],[]).
status() -> gen_server:call(swarm_session_scope:ref(?MODULE),status).
membership_view() ->
    swarm_published_state:get(swarm_membership_state,[membership],{[],unavailable}).
current() -> gen_server:call(swarm_session_scope:ref(?MODULE),current).
invite(TTL) -> gen_server:call(swarm_session_scope:ref(?MODULE),{invite,TTL}).
ban(Device,Banned) -> gen_server:call(swarm_session_scope:ref(?MODULE),{ban,Device,Banned}).
neighbourhoods() -> gen_server:call(swarm_session_scope:ref(?MODULE),neighbourhoods).
set_neighbourhoods(Prefs) -> gen_server:call(swarm_session_scope:ref(?MODULE),{set_neighbourhoods,Prefs}).
avoid(Peer,Flag) -> gen_server:call(swarm_session_scope:ref(?MODULE),{avoid,Peer,Flag}).
%% Forget is a local decision. Never publish it to the Swarm.
forget(Device) -> avoid(Device,true).
resend_chat() -> gen_server:cast(swarm_session_scope:ref(?MODULE),resend_chat).
media_connected(Peer) -> gen_server:cast(swarm_session_scope:ref(?MODULE),{media_connected,Peer}).

init([]) ->
    {Pub,Private} = swarm_authentication:identity(),Id = binary:encode_hex(Pub),
    {ok,Config} = swarm_session_scope:get_env(session_membership),
    _=swarm_published_state:open(swarm_membership_state),
    Policy=swarm_settings:component(session_policy),
    Policy:init(),
    {ok,publish_status(boot(Config,#{id => Id,private => Private,rejected => 0}))}.
%% Creating writes the permanent link; the creator then participates like anyone.
boot(#{mode := create,name := Name,receptions := URLs} = Config,#{id := Id} = S) ->
    ok = swarm_invitation:urls(URLs),true = swarm_session_operations:valid_name(Name),
    Nonce = maps:get(nonce,Config,swarm_hex:random(16)),Session = swarm_invitation:session_id(Id,Nonce),
    case maps:find(session,Config) of {ok,Wanted} -> Session = Wanted;error -> ok end,
    I0 = #{<<"v">> => 1,<<"type">> => <<"invitation">>,<<"session">> => Session,<<"authority">> => Id,
          <<"nonce">> => Nonce,<<"secret">> => swarm_hex:random(16),<<"receptions">> => URLs,<<"name">> => Name,
          <<"remote_control">> => maps:get(remote_control,Config,false)},
    %% A system Session (swarm_jobs): Nonce came from this seed and expiry.
    I = case Config of
        #{seed := Seed,expires := Expires} ->
            Nonce = swarm_invitation:system_nonce(Seed,Expires),
            I0#{<<"seed">> => Seed,<<"expires">> => Expires};
        _ -> I0
    end,
    %% The link carries no name: joiners learn it from this record.
    Started=start(swarm_invitation:link(I),I,maps:get(reception,Config,hd(URLs)),S),
    %% A system Session has no name.
    publish(case is_map_key(seed,Config) of
        true -> Started;
        false -> swarm_session_records:write(<<"session_name">>,#{<<"name">> => Name},Started)
    end);
boot(#{mode := join,invitation := Link} = Config,S) ->
    {_,I} = swarm_invitation:parse_invitation(Link),
    start(Link,I,maps:get(reception,Config,hd(maps:get(<<"receptions">>,I))),S).
start(Link,I,Primary,#{id := Id}=S) ->
    Session = maps:get(<<"session">>,I),URLs = maps:get(<<"receptions">>,I),true = lists:member(Primary,URLs),
    Secret = maps:get(<<"secret">>,I),Creator = maps:get(<<"authority">>,I),
    {Invitation,InvitationKey} = swarm_authentication:invitation_key(Secret),
    %% Privileges survive Leave and restarts: this Device's saved promise. The
    %% creator holds every privilege until it gives one up. The name it last
    %% knew stands until gossip brings the Session's record.
    Saved = maps:get(Session,swarm_device_store:load(held_privileges,#{}),#{}),
    Held = case Saved of
        #{held := H} -> swarm_privileges:saved(H);
        _ when Id=:=Creator -> swarm_privileges:creator();
        _ -> []
    end,
    ok=swarm_exclusions:restore(Session),
    Ready = (swarm_neighbourhoods:start(maps:merge(S,swarm_neighbours:initial())))#{envelope => swarm_authentication:envelope_key(Secret),invitation => Invitation,
        join => swarm_authentication:join(Session,Id,InvitationKey),link => Link,session => Session,authority => Creator,
        cap => swarm_invitation:mailbox(Secret),name => maps:get(name,Saved,maps:get(<<"name">>,I)),urls => URLs,primary => Primary,
        held => Held,settings => #{},state => authorized,remote_control => maps:get(<<"remote_control">>,I,false)},
    ok = swarm_reception:configure(Session,URLs,Primary,#{}),
    %% Nobody looks a system Session up: its members are told whom to contact.
    ok = case is_map_key(<<"expires">>,I) of true -> ok;false -> swarm_reception:advertise(maps:get(cap,Ready)) end,
    publish(checkpoint(swarm_privileges:promise_held(Ready))).

handle_call(Request,From,S) -> membership_changed(S,publish_result(S,on_call(Request,From,S))).
handle_cast(gossip_changed,S) -> membership_changed(S,publish_result(undefined,on_cast(gossip_changed,S)));
handle_cast(wishes_changed,S) -> publish_status(S),{noreply,S};
handle_cast(Request,S) -> membership_changed(S,publish_result(S,on_cast(Request,S))).
handle_info(Message,S) -> membership_changed(S,publish_result(S,swarm_neighbours:info(Message,S))).

publish_result(Old,{reply,_,Next}=Result) when Old=/=Next -> publish_status(Next),Result;
publish_result(Old,{noreply,Next}=Result) when Old=/=Next -> publish_status(Next),Result;
publish_result(_,Result) -> Result.

publish_status(S) ->
    Status=status_view(S),
    Privileges=maps:get(device_privileges,view(S)),
    ok=swarm_published_state:publish(swarm_membership_state,#{status => Status,privileges => Privileges,membership => membership_view(S)}),
    S.

published_status() ->
    swarm_published_state:get(swarm_membership_state,[status],#{state => ending}).

published_privileges() ->
    case swarm_published_state:read(swarm_membership_state) of
        {ok,#{value := #{status := #{state := authorized},privileges := Privileges}}} -> Privileges;
        _ -> #{}
    end.

membership_changed(S,{reply,_,Next}=Result) -> membership_changed(S,Next),Result;
membership_changed(S,{noreply,Next}=Result) -> membership_changed(S,Next),Result;
membership_changed(S,S) -> ok;
membership_changed(S,Next) ->
    case maps:get(active,S,undefined)=:=maps:get(active,Next,undefined) of
        true -> ok;
        false -> swarm_published_state:notify(neighbours_changed)
    end,
    %% Matching the input fields first skips even building the contact list on idle ticks.
    case {S,Next} of
        {#{state := State,held := Held,encountered := Seen,contacts := Contacts},
         #{state := State,held := Held,encountered := Seen,contacts := Contacts}} -> ok;
        _ -> case membership_view(S)=:=membership_view(Next) of
            true -> ok;
            false -> swarm_published_state:notify(membership_changed)
        end
    end.

status_view(S) ->
    #{id => maps:get(id,S),session => maps:get(session,S),privileges => swarm_privileges:names(maps:get(held,S)),
        remote_control => maps:get(remote_control,S,false),
        grant_holders => swarm_privileges:grant_holders(S),name => swarm_session_operations:name(S),owner => maps:get(authority,S),
        requests => swarm_privileges:open_requests(S),
        state => maps:get(state,S),grant_holder_present => grant_holder_present(S),
        neighbours => lists:sort(maps:keys(maps:get(active,S))),
        members => swarm_neighbours:known(S),participants => maps:get(present,S),neighbour_discovery => swarm_neighbours:discovery_status(S),
        neighbour_search => swarm_neighbours:search_status(S),rejected => maps:get(rejected,S)}.

membership_view(S) ->
    Current=case S of
        #{state := authorized,session := Session} -> {ok,Session,contacts(S)};
        _ -> unavailable
    end,
    {maps:get(held,S),Current}.

on_call(status,_,S) -> {reply,status_view(S),S};
on_call(current,_,#{state := authorized} = S) -> {reply,{ok,view(S)},S};
on_call(current,_,S) -> {reply,{error,maps:get(state,S)},S};
%% Every participant holds the same permanent link and may share it.
on_call({invite,_},_,S) -> {reply,{ok,maps:get(link,S)},S};
%% A ban stands against the Device's permanent ID for the Session; every
%% Device, the banned one included, acts on the record (on_cast ban_changed).
on_call({ban,Device,Banned},_,#{id := Id}=S) when is_boolean(Banned) ->
    case {Device=/=Id andalso swarm_hex:valid(Device,64),swarm_privileges:holds(ban,S)} of
        {false,_} -> {reply,{error,unknown_device},S};
        {true,false} -> {reply,{error,ban_privilege_required},S};
        {true,true} -> {reply,swarm_gossip:observe(Device,<<"ban">>,#{<<"banned">> => Banned}),S}
    end;
on_call(neighbourhoods,_,S) -> {reply,{ok,swarm_neighbourhoods:view(S)},S};
on_call({set_neighbourhoods,Input},_,S) -> swarm_neighbourhoods:configure(Input,S);
on_call({avoid,Device,Flag},_,#{id := Id,session := Session}=S) when is_boolean(Flag) ->
    case Device=/=Id andalso swarm_hex:valid(Device,64) of
        true ->
            ok=swarm_exclusions:avoid(Session,Device,Flag),
            Next=case Flag of true -> swarm_neighbours:forget(Device,S);false -> S end,
            {reply,ok,Next};
        false -> {reply,{error,unknown_device},S}
    end;
%% ---- Privileges (swarm_privileges) ----------------------------------------------------------
on_call({request_privilege,Wire},_,S) -> reply(swarm_privileges:request_in(Wire,S));
on_call({decline,Device,Wire},_,S) -> reply(swarm_privileges:decline_in(Device,Wire,S));
on_call({change,Held,Device,Wire},_,S) -> reply(swarm_privileges:change_in(Held,Device,Wire,S));
on_call({grant,Device,Wires},_,S) -> reply(swarm_privileges:set_in(Device,Wires,S));
%% ---- Session records (swarm_session_records) ------------------------------------------------
on_call({rename,Name},_,S) -> reply(swarm_session_operations:rename(Name,S));
on_call(Request,From,S) ->
    Policy=swarm_settings:component(session_policy),
    Policy:handle_call(Request,From,S).
reply({Reply,S}) -> {reply,Reply,S}.

%% The chat starts after this process and may miss the first publish.
on_cast(resend_chat,#{state := authorized}=S) -> chat_view(S),{noreply,S};
%% From gossip: another Device's wish, an answer about this Device, a ban.
on_cast({privilege_wish,From,Device,Wire,Rev},#{state := authorized}=S) ->
    Next = swarm_privileges:wished(swarm_privileges:holds(grant,S),Device,Wire,S),
    %% An automatic answer and this decision are queued in order to gossip.
    %% An open wish can continue while a manual decision is pending.
    swarm_gossip:pass_on(From,Device,<<"wish:",Wire/binary>>,Rev),
    {noreply,Next};
on_cast({answered,Wire},#{state := authorized}=S) -> {noreply,swarm_privileges:answered(Wire,S)};
%% A ban about this Device sends it away; about another, it is forgotten here.
on_cast({ban_changed,Device},#{state := authorized,id := Id}=S) ->
    {noreply,case swarm_gossip:banned(Device) of
        false -> publish(S);
        true when Device=:=Id -> banned(S);
        true -> swarm_neighbours:forget(Device,S)
    end};
%% Gossip started after this process (or again): what this Device promised
%% and wrote before is made now (gossip sends nothing for an unchanged record).
on_cast(gossip_started,#{state := authorized,settings := Settings}=S) ->
    swarm_privileges:promise_held(S),
    maps:foreach(fun(Topic,{_,Value}) -> swarm_gossip:observe(session,Topic,Value) end,Settings),
    {noreply,publish(S)};
%% Another Device's privileges or a Session setting changed (gossip).
%% A newly learned Session name is saved, for the next start.
on_cast(gossip_changed,#{state := authorized}=S) ->
    {noreply,publish(case swarm_session_operations:name(S)=:=maps:get(named,S,undefined) of true -> S;false -> checkpoint(S) end)};
%% A Device this one dealt with is shown locally. It is not a neighbour offer.
on_cast({encountered,Peer,_Revision},#{state := authorized}=S) ->
    {noreply,publish(swarm_neighbours:encounter(Peer,S))};
%% A Device said it is here or gone (gossip): presence changes now.
on_cast(refresh,S) -> {noreply,swarm_neighbours:refresh(S)};
on_cast({media_connected,Peer},#{state := authorized,session := Session}=S) ->
    swarm_sessions:remember_peer(Session,Peer),{noreply,S};
on_cast({introduction,Peer,Search},#{state := authorized}=S) ->
    {noreply,swarm_neighbours:introduction(Peer,Search,S)};
on_cast({neighbour_callback,Peer,Search,Value},#{state := authorized}=S) ->
    {noreply,swarm_neighbours:callback(Peer,Search,Value,S)};
on_cast({spares,Peer,Ids},#{state := authorized,spares := _,active := Active}=S) when is_map_key(Peer,Active) ->
    Blocked=fun swarm_exclusions:neighbour_blocked/1,
    case swarm_direct_path:connected(Peer) andalso not Blocked(Peer) of
        true -> {noreply,swarm_spares:received(Peer,Ids,erlang:monotonic_time(millisecond),Blocked,S)};
        false -> {noreply,S}
    end;
on_cast({spares,_,_},S) -> {noreply,S};
on_cast({neighbour,Peer,Join,Decision},#{state := authorized}=S) ->
    {noreply,swarm_neighbours:neighbour(Peer,Join,Decision,S)};
on_cast(Request,S) ->
    Policy=swarm_settings:component(session_policy),
    Policy:handle_cast(Request,S).

%% Banned: this Device leaves, gives up its privileges and forgets the link.
banned(S0) ->
    S = swarm_privileges:promise_held(checkpoint(S0#{held := []})),
    swarm_join:ended(self()),S#{state := ended}.
%% ---- Saving and publishing ---------------------------------------------------------------
%% Something this Device holds or wrote changed: saved and shown.
changed(S) -> publish(checkpoint(S)).
checkpoint(#{session := Session,link := Link,held := Held}=S) ->
    Saved = swarm_device_store:load(held_privileges,#{}),
    Kept = maps:from_list(lists:sublist(lists:reverse(lists:keysort(2,
        [{K,maps:get(at,V,0)} || {K,V} <- maps:to_list(maps:remove(Session,Saved))])),31)),
    Name = swarm_session_operations:name(S),
    ok = save(held_privileges,(maps:with(maps:keys(Kept),Saved))#{Session => #{link => Link,held => Held,name => Name,at => erlang:system_time(second)}}),
    swarm_join:remember(self(),#{name => Name,session => Session,config => #{mode => join,invitation => Link}}),S#{named => Name}.
save(Name,Data) ->
    try swarm_device_store:save(Name,Data)
    catch _:_ -> exit({membership_storage_failed,Name}) end.

%% What gossip and the audio processes read: the link's namespace (Session ID,
%% public invitation key, this Device's join certificate, envelope key), the
%% neighbours, and the privileges Devices promise (PLAN 4d).
view(#{id := Id}=S) ->
    Promised = (swarm_privileges:promised())#{Id => maps:get(held,S)},
    Privileges = maps:from_list([{D,maps:get(D,Promised,[])} || D <- lists:usort([Id|contacts(S)]++maps:keys(Promised))]),
    #{session => maps:get(session,S),invitation => maps:get(invitation,S),join => maps:get(join,S),
      envelope => maps:get(envelope,S),neighbours => lists:sort(maps:keys(maps:get(active,S))),contacts => contacts(S),
      device_privileges => Privileges,local_permissions => maps:get(held,S)}.
publish(#{state := authorized}=S) ->
    swarm_saved_sessions:touch(maps:get(session,S),swarm_session_operations:known_name(S)),
    View = chat_view(S),
    swarm_gossip:view(View),
    Policy=swarm_settings:component(session_policy),
    Policy:session_changed(S),S;
publish(S) -> S.
chat_view(S) ->
    View = view(S),chat({session_privileges,maps:get(device_privileges,View)}),View.
chat(Event) -> case swarm_session_scope:whereis(swarm_chat) of undefined -> ok;Chat -> Chat ! Event,ok end.

contacts(S) -> swarm_neighbours:contacts(S).
grant_holder_present(#{id := Self}=S) ->
    lists:any(fun(Id) -> Id=:=Self orelse lists:member(Id,maps:get(present,S)) end,swarm_privileges:grant_holders(S)).
format_status(Status) -> maps:map(fun(state,S) -> maps:with([id,session,state],S);(log,_) -> [];(_,_) -> redacted end,Status).
