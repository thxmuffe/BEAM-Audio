%% The OTP layer's direct paths to neighbours (PLAN 4c step 1): one link
%% (swarm_link) per neighbour, carrying the gossip exchange as plain datagrams.
%% Nothing here retransmits river records; the audio engine is not involved.
%%
%% Each side promises its path to the neighbour as gossip (topic `path`,
%% addressed to it): the link's setup. Gossip keeps only the newest promise,
%% so an old setup cannot come back. How a setup travels, and which servers a
%% link may use, is the network_events component's business. A callback to a
%% neighbour search carries its ID until a setup arrives.
%%
%% A path can carry introductions as soon as its link connects. Only accepted
%% neighbours carry the river. Pending paths and stuck reconnections expire.
-module(swarm_direct_path).
-behaviour(gen_server).
-export([start_link/0,probe/1,callback/2,activate/1,close/1,send/2,connected/0,connected/1,setting_up/1,setup/2,status/0,published_status/0,network_changed/0,route/1,local/1,route_kind/1,route_sample/1]).
-export([diagnostic_status/0]).
-ifdef(TEST).
-export([backoff/3,cooling/3]).
-endif.
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2]).
%% The largest datagram that crosses networks without IP fragmentation.
-define(DATAGRAM,1200).
-define(PENDING_MS,12000).
-define(MAX_PATHS,32).
-define(ROUTE_REFRESH_MS,1000).

start_link() -> gen_server:start_link(swarm_session_scope:registration(?MODULE),?MODULE,[],[]).

probe(Peer) -> cast({probe,Peer}).
callback(Peer,Search) -> cast({callback,Peer,Search}).
activate(Peer) -> cast({activate,Peer}).
%% Forget or Ban: drop the path; the Session's neighbour repair takes over.
close(Peer) -> cast({close,Peer}).
%% From gossip: a neighbour's newest path promise to this Device.
setup(Peer,Value) -> cast({setup,Peer,Value}).
%% ok when a connected path took the sealed packet; {error, no_path}, or
%% {error, too_large} for a packet that would need IP fragmentation.
send(Peer,Sealed) when byte_size(Sealed) > ?DATAGRAM -> _=Peer,{error,too_large};
send(Peer,Sealed) ->
    try ets:lookup(table(),Peer) of
        [{Peer,Handle}] -> swarm_link:send(Handle,Sealed);
        _ -> {error,no_path}
    catch error:badarg -> {error,no_path}  % no direct paths in this Session scope
    end.
status() -> gen_server:call(swarm_session_scope:ref(?MODULE),status).
%% Inspect's worker reads each link itself; the path owner only supplies handles.
%% This adds no polling to the ordinary graph or packet handling.
diagnostic_status() ->
    case swarm_session_scope:whereis(?MODULE) of
        undefined -> #{};
        Owner ->
            {View,Handles}=gen_server:call(Owner,diagnostic_links,1000),
            lists:foldl(fun({Peer,Handle},V) ->
                V#{Peer := (maps:get(Peer,V))#{ice => swarm_link:diagnostics(Handle)}}
            end,View,Handles)
    end.
published_status() ->
    swarm_published_state:get(swarm_direct_path_state,[],#{}).
%% Gossip reads the last route classification without waiting for ICE.
route(Peer) ->
    case route_kind(Peer) of local -> direct;Other -> Other end.
local(Peer) -> route_kind(Peer)=:=local.
route_kind(Peer) ->
    try ets:lookup_element(table(),{route,Peer},2,unknown)
    catch error:badarg -> unknown end.

%% The route and its local observation time come from the same ICE read.
route_sample(Peer) ->
    try ets:lookup(table(),{route,Peer}) of
        [{_,Route,At}] -> {Route,erlang:monotonic_time(millisecond)-At};
        _ -> {unknown,unknown}
    catch error:badarg -> {unknown,unknown} end.

%% Keep one route read per path in flight, outside both packet handlers.
refresh_route(Peer,#{link := Link}=Path,Now) when not is_map_key(route_request,Path) ->
    case Now >= maps:get(route_refresh,Path,Now) of
        true ->
            Owner=self(),Ref=make_ref(),Handle=swarm_link:handle(Link),
            swarm_session_scope:spawn(fun() -> Owner ! {route_read,Peer,Ref,swarm_link:route(Handle)} end),
            Path#{route_request => Ref,route_refresh => Now+?ROUTE_REFRESH_MS};
        false -> Path
    end;
refresh_route(_,Path,_) -> Path.

clear_route(Peer,Path) ->
    ets:delete(table(),{route,Peer}),
    maps:without([route_request,route_refresh],Path).

%% This Device's network path changed (the host saw it): every path is set up
%% again at once, in every Session, instead of waiting for ICE to fail.
network_changed() -> [gen_server:cast(P,network_changed) || P <- swarm_session_scope:all(?MODULE)],ok.
%% Accepted neighbours whose paths are up (local read).
connected() ->
    try [P || {{neighbour,P},true} <- ets:match_object(table(),{{neighbour,'_'},true}),connected(P)]
    catch error:badarg -> [] end.
%% Whether this side's path to Peer is connected now (a local read, no call).
connected(Peer) -> try ets:member(table(),Peer) catch error:badarg -> false end.
%% A first connection or reconnection is already being set up; discovery
%% should not start another probe on top of it.
setting_up(Peer) -> try ets:member(table(),{setup,Peer}) catch error:badarg -> false end.
cast(Message) -> gen_server:cast(swarm_session_scope:ref(?MODULE),Message).

init([]) ->
    process_flag(trap_exit,true),
    swarm_session_scope:new_table(?MODULE,[named_table,protected,set,{read_concurrency,true}]),
    _=swarm_published_state:open(swarm_direct_path_state),
    notify_session(path_ready),
    {ok,#{id => swarm_authentication:device_id(),paths => #{},handles => #{}}}.

handle_cast(Request,S) -> publish_result(S,on_cast(Request,S)).
handle_info(Message,S) -> publish_result(S,on_info(Message,S)).

publish_result(#{paths := Previous},{noreply,#{paths := Paths}}=Result) when Previous=/=Paths ->
    View=path_view(Paths),
    ok=swarm_published_state:publish(swarm_direct_path_state,View,maps:map(fun(_,#{state := State}) -> State end,View)),
    Result;
publish_result(_,Result) -> Result.

path_view(Paths) -> maps:map(fun(Peer,#{link := Link}=P) ->
    View=maps:merge(maps:with([received,neighbour],P),swarm_link:status(Link)),
    case ets:lookup_element(table(),{limited,Peer},2,0) of
        0 -> View;
        N -> View#{limited => N,received := maps:get(received,P)+N}
    end
end,Paths).

%% #{Peer => #{state, received}}: received includes rate-limited datagrams.
handle_call(status,_,#{paths := Paths}=S) ->
    {reply,path_view(Paths),S};
handle_call(diagnostic_links,_,#{paths := Paths}=S) ->
    {reply,{path_view(Paths),[{Peer,swarm_link:handle(L)} || {Peer,#{link := L}} <- maps:to_list(Paths)]},S};
handle_call(_,_,S) -> {reply,{error,unsupported},S}.

on_cast({probe,Peer},S) -> {noreply,open(Peer,none,S)};
on_cast({callback,Peer,Search},#{paths := Paths}=S) ->
    case maps:find(Peer,Paths) of
        {ok,#{link := Link}=Path} ->
            Next=Path#{search := Search},
            %% A setup already known goes out now; otherwise `ready` sends it.
            case swarm_link:setup(Link) of
                {ok,_} -> promise(Peer,Next),{noreply,S};
                none -> {noreply,put_path(Peer,Next,S)}
            end;
        error -> {noreply,open(Peer,Search,S)}
    end;
on_cast({activate,Peer},#{paths := Paths}=S) ->
    case maps:find(Peer,Paths) of
        {ok,#{link := Link,neighbour := false}=Path} ->
            ets:insert(table(),{{neighbour,Peer},true}),
            Connected=swarm_link:connected(Link),
            [greet(Peer) || Connected],
            Next=Path#{neighbour := true},
            {noreply,put_path(Peer,case Connected of true -> cancel_expiry(Next);false -> Next end,S)};
        _ -> {noreply,S}
    end;
on_cast({close,Peer},S) -> {noreply,close(Peer,S)};
%% A new network: every path starts over (renew/3). A neighbour's path worked
%% until now, so it may use a relay at once: mobile data often allows no quick
%% direct path, and trying that first left 21 s of silence (2026-12-22).
on_cast(network_changed,#{paths := Paths}=S) ->
    logger:notice("Direct paths: network changed; setting up again"),
    Restarted=maps:fold(fun(Peer,Path,Acc) -> renew(Peer,Path,Acc) end,maps:remove(backoff,S),Paths),
    {noreply,Restarted};
%% The other side's setup shows it is there now, so the wait after a failed try
%% does not apply: dropping it let two Devices keep missing each other.
on_cast({setup,Peer,Value},S0) ->
    #{paths := Paths}=S=open_link(Peer,none,S0),
    {noreply,case maps:find(Peer,Paths) of
        {ok,#{link := Link}=Path} ->
            Accepted=swarm_link:accept(Value,Link),
            log_received(Peer,element(1,Accepted),cooling(Peer,erlang:monotonic_time(millisecond),S)),
            case Accepted of
                {ignore,_} -> S;
                {send,Next} -> Sent=Path#{link := Next,search := none},promise(Peer,Sent),put_path(Peer,Sent,S);
                {restarted,Next} -> put_path(Peer,(unavailable(Peer,Path))#{link := Next,search := none},S)
            end;
        error -> log_received(Peer,no_room,false),S
    end};
on_cast(_,S) -> {noreply,S}.

on_info({'EXIT',Handle,_},#{handles := Handles}=S) ->
    case maps:find(Handle,Handles) of
        {ok,Peer} -> {noreply,failed(Peer,S)};
        error -> {noreply,S}
    end;
on_info({timeout,Ref,{path_expired,Peer}},#{paths := Paths}=S) ->
    case maps:find(Peer,Paths) of
        {ok,#{expiry := Ref}=Path} ->
            logger:notice("Direct path to ~ts did not become a working neighbour before its setup deadline",[binary:part(Peer,0,min(12,byte_size(Peer)))]),
            log_setup(Peer,Path),
            relay_needed(Peer),
            {noreply,setup_failed(Peer,S)};
        _ -> {noreply,S}
    end;
on_info({route_read,Peer,Ref,Route},#{paths := Paths}=S) ->
    case maps:find(Peer,Paths) of
        {ok,#{link := Link,route_request := Ref}=Path} ->
            case swarm_link:connected(Link) of
                true ->
                    ets:insert(table(),{{route,Peer},Route,erlang:monotonic_time(millisecond)}),
                    {noreply,put_path(Peer,maps:remove(route_request,Path),S)};
                false -> {noreply,S}
            end;
        _ -> {noreply,S}
    end;
on_info(Message,#{handles := Handles}=S) ->
    case swarm_link:message(Message) of
        {Handle,Event} when is_map_key(Handle,Handles) ->
            Peer=maps:get(Handle,Handles),
            #{link := Link}=Path=maps:get(Peer,maps:get(paths,S)),
            {Meaning,Next}=swarm_link:event(Event,Link),
            {noreply,event(Peer,Meaning,Path,Path#{link := Next},S)};
        _ -> {noreply,S}
    end.

terminate(_,#{paths := Paths}) ->
    [swarm_link:close(L) || #{link := L} <- maps:values(Paths)],ok.

%% ---- Paths ------------------------------------------------------------------------
role(Peer,#{id := Id}) -> case Id<Peer of true -> controlling;false -> controlled end.

open(Peer,Search,S) ->
    case cooling(Peer,erlang:monotonic_time(millisecond),S) of
        true -> S;
        false -> open_link(Peer,Search,S)
    end.

open_link(Peer,Search,#{paths := Paths,handles := Handles}=S) ->
    case maps:is_key(Peer,Paths) orelse map_size(Paths)>=?MAX_PATHS of
        true -> S;
        false ->
            Link=swarm_link:open(role(Peer,S),(swarm_settings:component(network_events)):ice_servers(Peer)),
            ets:insert(table(),{{setup,Peer},true}),
            Path=arm_expiry(Peer,#{link => Link,received => 0,search => Search,neighbour => false}),
            S#{paths := Paths#{Peer => Path},
               handles := Handles#{swarm_link:handle(Link) => Peer}}
    end.

close(Peer,S) -> close(Peer,S,true).
close(Peer,#{paths := Paths,handles := Handles}=S,Notify) ->
    case maps:take(Peer,Paths) of
        {#{link := Link}=Path,Rest} ->
            _=cancel_expiry(Path),
            swarm_link:close(Link),
            ets:delete(table(),Peer),ets:delete(table(),{setup,Peer}),ets:delete(table(),{limited,Peer}),
            ets:delete(table(),{neighbour,Peer}),ets:delete(table(),{route,Peer}),
            (swarm_settings:component(network_events)):path_closed(Peer),
            [notify_session({path_down,Peer}) || Notify],
            S#{paths := Rest,handles := maps:remove(swarm_link:handle(Link),Handles)};
        error -> S
    end.

failed(Peer,S) ->
    logger:notice("Direct path to ~ts failed; river records skip this path",[binary:part(Peer,0,12)]),
    case maps:find(Peer,maps:get(paths,S)) of {ok,Path} -> log_setup(Peer,Path);error -> ok end,
    relay_needed(Peer),
    setup_failed(Peer,S).

%% A lost working link deserves immediate repair. Back off only when setup
%% itself failed. Probes, callbacks and incoming offers share this gate.
setup_failed(Peer,#{paths := Paths}=S) ->
    #{link := Link}=maps:get(Peer,Paths),
    Closed=close(Peer,S),
    case swarm_link:connected(Link) of
        true -> Closed;
        false -> backoff(Peer,erlang:monotonic_time(millisecond),Closed)
    end.

cooling(Peer,Now,S) ->
    case maps:find(Peer,maps:get(backoff,S,#{})) of
        {ok,{_,Until,_}} -> Now<Until;
        error -> false
    end.

%% Equal jitter over the upper half of a doubling window, capped at 60 s.
%% Forget old streaks after ten minutes and bound churn per Session.
backoff(Peer,Now,S) ->
    Recent=maps:filter(fun(_,{_,_,At}) -> Now-At<600000 end,maps:get(backoff,S,#{})),
    {Previous,_,_}=maps:get(Peer,Recent,{1000,0,0}),
    Window=min(60000,Previous*2),
    Delay=Window div 2+rand:uniform(Window div 2),
    Kept=case map_size(Recent)>=256 andalso not is_map_key(Peer,Recent) of
        true ->
            {_,Oldest}=lists:min([{At,P} || {P,{_,_,At}} <- maps:to_list(Recent)]),
            maps:remove(Oldest,Recent);
        false -> Recent
    end,
    S#{backoff => Kept#{Peer => {Window,Now+Delay,Now}}}.

log_received(Peer,Outcome,Waiting) ->
    logger:notice("Direct path setup received from ~ts: ~ts~ts",[binary:part(Peer,0,min(12,byte_size(Peer))),
        Outcome,case Waiting of true -> " (during the wait)";false -> "" end]).

%% Bounded setup facts survive in the ordinary CLI-readable log after close.
%% No ICE passwords, candidate addresses or process internals are exposed.
%% The ICE summary (candidate types, pair states, check counts) tells a path
%% that had no relay candidate from one whose checks never got an answer.
log_setup(Peer,#{link := Link}=Path) ->
    logger:notice("Direct path setup to ~ts: ~ts",[binary:part(Peer,0,min(12,byte_size(Peer))),
        json:encode((maps:get(Peer,path_view(#{Peer => Path})))#{ice => swarm_link:diagnostics(swarm_link:handle(Link))})]).

%% This side's network changed: a fresh link, because a restarted one keeps
%% the servers it began with. As controller its setup is a new offer; as
%% controlled it answers nothing, so the controller offers again (swarm_link).
renew(Peer,#{link := Link,neighbour := Neighbour},S) ->
    [relay_needed(Peer) || Neighbour],
    %% Keep acceptance, but free the working-neighbour slot while reconnecting.
    [notify_session({path_down,Peer}) || Neighbour,swarm_link:connected(Link)],
    #{paths := Paths}=Next=open(Peer,none,close(Peer,S,false)),
    [ets:insert(table(),{{neighbour,Peer},true}) || Neighbour],
    put_path(Peer,(maps:get(Peer,Paths))#{neighbour := Neighbour},Next).

%% ICE checks detect a silent connected peer. Our deadline covers setup and
%% restart, where no successful pair exists for those checks to time out.
%% Repeated setup messages must not keep extending a stalled attempt.
arm_expiry(_,#{expiry := _}=Path) -> Path;
arm_expiry(Peer,Path) -> Path#{expiry => erlang:start_timer(?PENDING_MS,self(),{path_expired,Peer})}.
cancel_expiry(Path) ->
    case maps:take(expiry,Path) of
        {Ref,Next} -> erlang:cancel_timer(Ref),Next;
        error -> Path
    end.
%% The link stopped carrying packets while the path stays.
unavailable(Peer,#{link := Link}=Path) ->
    ets:delete(table(),Peer),ets:insert(table(),{{setup,Peer},true}),
    [notify_session({path_down,Peer}) || maps:get(neighbour,Path),swarm_link:connected(Link)],
    arm_expiry(Peer,clear_route(Peer,Path)).

promise(Peer,#{link := Link,search := Search}) ->
    case swarm_link:setup(Link) of
        {ok,Setup} -> (swarm_settings:component(network_events)):path(Peer,Setup,Search);
        none -> ok
    end.

%% A link's event (swarm_link:event/2), with the path before and after it.
event(Peer,ready,_,Path,S) -> promise(Peer,Path),put_path(Peer,Path,S);
event(Peer,up,#{link := Before},#{link := Link,neighbour := Neighbour}=Path,S) ->
    ets:insert(table(),{Peer,swarm_link:handle(Link)}),ets:delete(table(),{setup,Peer}),
    New=not swarm_link:connected(Before),
    [notify_session(case Neighbour of true -> {path_restored,Peer};false -> {path_up,Peer} end) || New],
    [greet(Peer) || New,Neighbour],
    Ready=case Neighbour of true -> cancel_expiry(Path);false -> Path end,
    Connected=maps:remove(route_refresh,Ready),
    ReadyState=S#{backoff => maps:remove(Peer,maps:get(backoff,S,#{}))},
    put_path(Peer,refresh_route(Peer,Connected,erlang:monotonic_time(millisecond)),ReadyState);
event(Peer,down,Before,#{link := Link},S) -> put_path(Peer,(unavailable(Peer,Before))#{link := Link},S);
event(Peer,failed,_,_,S) -> failed(Peer,S);
%% Data stays on the datagram path.
event(Peer,{data,Sealed},_,Path,S) ->
    Now=erlang:monotonic_time(millisecond),
    case swarm_rate_limit:take(datagram,maps:get(bucket,Path,undefined),Now) of
        drop ->
            %% No graph publication or message to gossip on a drop.
            ets:update_counter(table(),{limited,Peer},1,{{limited,Peer},0}),S;
        {ok,Bucket} -> deliver(Peer,Sealed,Path#{bucket => Bucket},Now,S)
    end;
event(Peer,ignore,_,Path,S) -> put_path(Peer,Path,S).

deliver(Peer,Sealed,#{link := Link,received := N}=Path,Now,S) ->
    (swarm_settings:component(network_events)):datagram(Peer,Sealed),
    Next=case swarm_link:connected(Link) of
        true ->
            ets:insert(table(),{Peer,swarm_link:handle(Link)}),
            %% A selected pair can change without a new connection-state event.
            refresh_route(Peer,Path,Now);
        false -> Path
    end,
    put_path(Peer,Next#{received := N+1},S).

put_path(Peer,Path,#{paths := Paths}=S) -> S#{paths := Paths#{Peer => Path}}.
notify_session(Message) -> (swarm_settings:component(network_events)):notify_session(Message).
greet(Peer) -> (swarm_settings:component(network_events)):greet(Peer).
relay_needed(Peer) -> (swarm_settings:component(network_events)):relay_needed(Peer).

table() -> swarm_session_scope:table(?MODULE).
