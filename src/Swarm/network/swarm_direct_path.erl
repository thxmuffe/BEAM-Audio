%% The OTP layer's direct paths to neighbours (PLAN 4c step 1): one ICE agent
%% (ex_ice, pure BEAM) per neighbour, carrying the gossip exchange as plain
%% datagrams. Nothing here retransmits river records; the audio engine is not
%% involved.
%%
%% Each side promises its path to the neighbour as gossip (topic `path`,
%% addressed to it): its ICE credentials and candidates, and which of the
%% neighbour's agents they answer (`to`). Gossip keeps only the newest promise,
%% so an old setup cannot come back. A first contact exchanges setup through
%% Reception. A callback carries the search ID until setup is answered.
%%
%% ICE offer and answer (RFC 8445): the Device with the smaller ID controls.
%%   - The controlled side follows the controller's newest credentials: setting
%%     new remote credentials on an agent that had others restarts it (ex_ice),
%%     with new local credentials, and it answers with `to` naming them.
%%   - The controller takes an answer only when it names its current agent. If
%%     an answer to its current agent carries new credentials, the other side
%%     restarted: the controller restarts its agent and offers again.
%% A restarted agent has no remote credentials, so the answer it then gets is
%% simply taken: an answer never starts another round.
%%
%% This side sends on a path only while its own agent is connected: ex_ice
%% silently drops data in any other state, and a datagram arriving proves only
%% that the neighbour's side works. A datagram is handed to swarm_gossip.
%%
%% A path can carry introductions as soon as ICE connects. Only accepted
%% neighbours carry the river. Pending paths and stuck reconnections expire.
-module(swarm_direct_path).
-behaviour(gen_server).
-export([start_link/0,probe/2,callback/2,activate/1,close/1,send/2,connected/0,connected/1,setting_up/1,setup/3,status/0,published_status/0,network_changed/0,route/1]).
-export([diagnostic_status/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2]).
-ifdef(TEST).
-export([answer/3,ice_servers/1,candidates/1,selected_route/1]).
-endif.
%% A path promise fits one datagram: at most this many candidates, and at
%% most ?CANDIDATE_BYTES of them in all (swarm_gossip checks the same).
-define(CANDIDATES,8).
-define(CANDIDATE_BYTES,640).
%% The largest datagram that crosses networks without IP fragmentation.
-define(DATAGRAM,1200).
-define(PENDING_MS,12000).
-define(MAX_PATHS,32).
-define(ROUTE_REFRESH_MS,1000).

start_link() -> gen_server:start_link(swarm_session_scope:registration(?MODULE),?MODULE,[],[]).

probe(Peer,Via) -> cast({probe,Peer,Via}).
callback(Peer,Search) -> cast({callback,Peer,Search}).
activate(Peer) -> cast({activate,Peer}).
%% Forget or Ban: drop the path; the Session's neighbour repair takes over.
close(Peer) -> cast({close,Peer}).
%% From gossip: a neighbour's newest path promise to this Device.
setup(Peer,Value,Via) -> cast({setup,Peer,Value,Via}).
%% ok when a connected path took the sealed packet; {error, no_path}, or
%% {error, too_large} for a packet that would need IP fragmentation.
send(Peer,Sealed) when byte_size(Sealed) > ?DATAGRAM -> _=Peer,{error,too_large};
send(Peer,Sealed) ->
    try ets:lookup(table(),Peer) of
        [{Peer,Agent}] -> 'Elixir.ExICE.ICEAgent':send_data(Agent,Sealed);
        _ -> {error,no_path}
    catch error:badarg -> {error,no_path}  % no direct paths in this Session scope
    end.
status() -> gen_server:call(swarm_session_scope:ref(?MODULE),status).
%% Inspect's worker reads ICE itself; the path owner only supplies references.
%% This adds no polling to the ordinary graph or packet handling.
diagnostic_status() ->
    case swarm_session_scope:whereis(?MODULE) of
        undefined -> #{};
        Owner ->
            {View,Agents}=gen_server:call(Owner,diagnostic_agents,1000),
            lists:foldl(fun({Peer,Agent},V) ->
                V#{Peer := (maps:get(Peer,V))#{ice => swarm_ice_diagnostics:snapshot(Agent)}}
            end,View,Agents)
    end.
published_status() ->
    swarm_published_state:get(swarm_direct_path_state,[],#{}).
%% Gossip reads the last route classification without waiting for ICE.
route(Peer) ->
    try ets:lookup_element(table(),{route,Peer},2,unknown)
    catch error:badarg -> unknown end.

%% ExICE 0.16.1's stats omit the selected pair ID, so inspect its local
%% state. Keep one read per path in flight, outside both packet handlers.
refresh_route(Peer,#{agent := Agent}=Path,Now) when not is_map_key(route_request,Path) ->
    case Now >= maps:get(route_refresh,Path,Now) of
        true ->
            Owner=self(),Ref=make_ref(),
            swarm_session_scope:spawn(fun() ->
                Route=try selected_route(sys:get_state(Agent,100)) catch exit:_ -> unknown end,
                Owner ! {route_read,Peer,Ref,Route}
            end),
            Path#{route_request => Ref,route_refresh => Now+?ROUTE_REFRESH_MS};
        false -> Path
    end;
refresh_route(_,Path,_) -> Path.

clear_route(Peer,Path) ->
    ets:delete(table(),{route,Peer}),
    maps:without([route_request,route_refresh],Path).

selected_route(#{ice_agent := #{selected_pair_id := Id,checklist := Pairs,
                              local_cands := Locals,remote_cands := Remotes}}) ->
    case maps:find(Id,Pairs) of
        {ok,#{local_cand_id := L,remote_cand_id := R}} ->
            case {maps:get(L,Locals,undefined),maps:get(R,Remotes,undefined)} of
                {#{base := #{type := relay}},_} -> server;
                {_,#{type := relay}} -> server;
                {#{base := #{type := LT}},#{type := RT}}
                        when (LT=:=host orelse LT=:=srflx orelse LT=:=prflx),
                             (RT=:=host orelse RT=:=srflx orelse RT=:=prflx) -> direct;
                _ -> unknown
            end;
        _ -> unknown
    end;
selected_route(_) -> unknown.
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
%% should not start another probe on top of it. Reception carries setup.
setting_up(Peer) -> try ets:member(table(),{setup,Peer}) catch error:badarg -> false end.
cast(Message) -> gen_server:cast(swarm_session_scope:ref(?MODULE),Message).

%% What a setup from a neighbour means for this side's path to it:
%% take (set the remote credentials), restart or offer (controller only), or ignore.
%% A controlled side that starts over (its network changed) sends new
%% credentials that answer nothing (`to` null): the controller restarts and
%% offers once more. One still waiting for its first answer sends its offer
%% again: the side that started over never saw it.
answer(_,#{remote := {U,_}},#{<<"ufrag">> := U}) -> ignore;
answer(controlled,_,_) -> take;
answer(controlling,#{local := L}=Path,#{<<"to">> := L}) ->
    case maps:is_key(remote,Path) of false -> take;true -> restart end;
answer(controlling,#{remote := _},#{<<"to">> := null}) -> restart;
answer(controlling,#{local := _},#{<<"to">> := null}) -> offer;
answer(controlling,_,_) -> ignore.

init([]) ->
    process_flag(trap_exit,true),
    swarm_session_scope:new_table(?MODULE,[named_table,protected,set,{read_concurrency,true}]),
    _=swarm_published_state:open(swarm_direct_path_state),
    notify_session(path_ready),
    {ok,#{id => swarm_authentication:device_id(),paths => #{},agents => #{}}}.

handle_cast(Request,S) -> publish_result(S,on_cast(Request,S)).
handle_info(Message,S) -> publish_result(S,on_info(Message,S)).

publish_result(#{paths := Previous},{noreply,#{paths := Paths}}=Result) when Previous=/=Paths ->
    View=path_view(Paths),
    ok=swarm_published_state:publish(swarm_direct_path_state,View,maps:map(fun(_,P) -> maps:get(state,P) end,View)),
    Result;
publish_result(_,Result) -> Result.

path_view(Paths) -> maps:map(fun(_,P) ->
    (maps:with([state,received,neighbour,remote_candidates],P))#{
        local_candidates => length(maps:get(candidates,P,[])),
        local_ready => maps:is_key(local,P),remote_ready => maps:is_key(remote,P)}
end,Paths).

%% #{Peer => #{state, received}}: received counts datagrams that came on the path.
handle_call(status,_,#{paths := Paths}=S) ->
    {reply,path_view(Paths),S};
handle_call(diagnostic_agents,_,#{paths := Paths}=S) ->
    {reply,{path_view(Paths),[{Peer,maps:get(agent,P)} || {Peer,P} <- maps:to_list(Paths)]},S};
handle_call(_,_,S) -> {reply,{error,unsupported},S}.

on_cast({probe,Peer,Via},S) -> {noreply,open(Peer,Via,S)};
on_cast({callback,Peer,Search},#{paths := Paths}=S) ->
    Via={callback,Search},
    case maps:find(Peer,Paths) of
        {ok,#{local := _}=Path} -> promise(Peer,Path#{via := Via}),{noreply,S};
        {ok,Path} -> {noreply,put_path(Peer,Path#{via := Via},S)};
        error -> {noreply,open(Peer,Via,S)}
    end;
on_cast({activate,Peer},#{paths := Paths}=S) ->
    case maps:find(Peer,Paths) of
        {ok,#{state := State,neighbour := false}=Path} ->
            ets:insert(table(),{{neighbour,Peer},true}),
            [greet(Peer) || State=:=connected],
            Next=Path#{neighbour := true},
            {noreply,put_path(Peer,case State of connected -> cancel_expiry(Next);_ -> Next end,S)};
        _ -> {noreply,S}
    end;
on_cast({close,Peer},S) -> {noreply,close(Peer,S)};
%% A new network: every path starts over (renew/3). A neighbour's path worked
%% until now, so it may use a relay at once: mobile data often allows no quick
%% direct path, and trying that first left 21 s of silence (2026-12-22).
on_cast(network_changed,#{paths := Paths}=S) ->
    logger:notice("Direct paths: network changed; setting up again"),
    Restarted=maps:fold(fun(Peer,Path,Acc) -> renew(Peer,Path,Acc) end,S,Paths),
    {noreply,Restarted};
on_cast({setup,Peer,Value,Via},S0) ->
    #{paths := Paths}=S=open(Peer,Via,S0),
    {noreply,case maps:find(Peer,Paths) of
        {ok,Path} ->
            case answer(role(Peer,S),Path,Value) of
                ignore -> S;
                offer -> Next=Path#{via := Via},promise(Peer,Next),put_path(Peer,Next,S);
                take -> remote(Peer,Path#{via := Via},Value,S);
                restart -> restart(Peer,Path#{via := Via},S)
            end;
        error -> S
    end};
on_cast(_,S) -> {noreply,S}.

on_info({ex_ice,Agent,Event},#{agents := Agents}=S) ->
    case maps:find(Agent,Agents) of
        {ok,Peer} -> {noreply,event(Peer,Event,maps:get(Peer,maps:get(paths,S)),S)};
        error -> {noreply,S}
    end;
on_info({'EXIT',Agent,_},#{agents := Agents}=S) ->
    case maps:find(Agent,Agents) of
        {ok,Peer} -> {noreply,failed(Peer,S)};
        error -> {noreply,S}
    end;
on_info({timeout,Ref,{path_expired,Peer,Agent}},#{paths := Paths}=S) ->
    case maps:find(Peer,Paths) of
        {ok,#{agent := Agent,expiry := Ref}=Path} ->
            logger:notice("Direct path to ~ts did not become a working neighbour before its setup deadline",[binary:part(Peer,0,min(12,byte_size(Peer)))]),
            log_setup(Peer,Path),
            swarm_reception_sup:relay_needed(Peer),
            {noreply,close(Peer,S)};
        _ -> {noreply,S}
    end;
on_info({route_read,Peer,Ref,Route},#{paths := Paths}=S) ->
    case maps:find(Peer,Paths) of
        {ok,#{state := connected,route_request := Ref}=Path} ->
            ets:insert(table(),{{route,Peer},Route}),
            {noreply,put_path(Peer,maps:remove(route_request,Path),S)};
        _ -> {noreply,S}
    end;
on_info(_,S) -> {noreply,S}.

terminate(_,#{agents := Agents}) ->
    [stop(A) || A <- maps:keys(Agents)],ok.
stop(Agent) -> try swarm_stall:measure({'Elixir.ExICE.ICEAgent',stop,1},
    fun() -> 'Elixir.ExICE.ICEAgent':stop(Agent) end) catch exit:_ -> ok end.

%% ---- Paths ------------------------------------------------------------------------
role(Peer,#{id := Id}) -> case Id<Peer of true -> controlling;false -> controlled end.

open(Peer,Via,#{paths := Paths,agents := Agents}=S) ->
    case maps:is_key(Peer,Paths) orelse map_size(Paths)>=?MAX_PATHS of
        true -> S;
        false ->
            {ok,Agent}=swarm_ice_agent:start_link([{role,role(Peer,S)},{ice_servers,ice_servers(Peer)}|ice_options()]),
            'Elixir.ExICE.ICEAgent':gather_candidates(Agent),
            ets:insert(table(),{{setup,Peer},true}),
            Path=arm_expiry(Peer,#{agent => Agent,state => gathering,candidates => [],received => 0,
                                  via => Via,neighbour => false}),
            S#{paths := Paths#{Peer => Path},
               agents := Agents#{Agent => Peer}}
    end.

close(Peer,S) -> close(Peer,S,true).
close(Peer,#{paths := Paths,agents := Agents}=S,Notify) ->
    case maps:take(Peer,Paths) of
        {#{agent := Agent}=Path,Rest} ->
            _=cancel_expiry(Path),
            unlink(Agent),stop(Agent),
            ets:delete(table(),Peer),ets:delete(table(),{setup,Peer}),
            ets:delete(table(),{neighbour,Peer}),ets:delete(table(),{route,Peer}),
            (swarm_settings:component(network_events)):path_closed(Peer),
            [notify_session({path_down,Peer}) || Notify],
            S#{paths := Rest,agents := maps:remove(Agent,Agents)};
        error -> S
    end.

failed(Peer,S) ->
    logger:notice("Direct path to ~ts failed; river records skip this path",[binary:part(Peer,0,12)]),
    case maps:find(Peer,maps:get(paths,S)) of {ok,Path} -> log_setup(Peer,Path);error -> ok end,
    swarm_reception_sup:relay_needed(Peer),
    close(Peer,S).

%% Bounded setup facts survive in the ordinary CLI-readable log after close.
%% No ICE passwords, candidate addresses or process internals are exposed.
%% The ICE summary (candidate types, pair states, check counts) tells a path
%% that had no relay candidate from one whose checks never got an answer.
log_setup(Peer,#{agent := Agent}=Path) ->
    logger:notice("Direct path setup to ~ts: ~ts",[binary:part(Peer,0,min(12,byte_size(Peer))),
        json:encode((maps:get(Peer,path_view(#{Peer => Path})))#{ice => swarm_ice_diagnostics:snapshot(Agent)})]).

%% The neighbour's credentials and candidates. An agent that already had remote
%% credentials restarts (ex_ice) and gathers again, then answers.
remote(Peer,#{agent := Agent}=Path,#{<<"ufrag">> := U,<<"pwd">> := P,<<"candidates">> := Cs},S) ->
    Restarts=maps:is_key(remote,Path),
    'Elixir.ExICE.ICEAgent':set_remote_credentials(Agent,U,P),
    [ 'Elixir.ExICE.ICEAgent':add_remote_candidate(Agent,C) || C <- maps:values(Cs)],
    'Elixir.ExICE.ICEAgent':end_of_candidates(Agent),
    Next=Path#{remote => {U,P},remote_candidates => map_size(Cs)},
    case Restarts of
        true -> put_path(Peer,regather(Peer,Next),S);
        false ->
            %% Its answer now names these credentials.
            [promise(Peer,Next) || maps:is_key(local,Next)],
            put_path(Peer,Next,S)
    end.

%% This side's network changed: a fresh agent, because a restarted one keeps
%% the servers it began with. As controller its credentials are a new offer;
%% as controlled they answer nothing, so the controller offers again (answer/3).
renew(Peer,#{neighbour := Neighbour}=Path,S) ->
    [swarm_reception_sup:relay_needed(Peer) || Neighbour],
    %% Keep acceptance, but free the working-neighbour slot while reconnecting.
    [notify_session({path_down,Peer}) || Neighbour,maps:get(state,Path)=:=connected],
    #{paths := Paths}=Next=open(Peer,reception,close(Peer,S,false)),
    [ets:insert(table(),{{neighbour,Peer},true}) || Neighbour],
    put_path(Peer,(maps:get(Peer,Paths))#{neighbour := Neighbour},Next).

%% The controller's new offer after the other side restarted.
restart(Peer,#{agent := Agent}=Path,S) ->
    'Elixir.ExICE.ICEAgent':restart(Agent),
    put_path(Peer,regather(Peer,maps:without([remote,remote_candidates],Path)),S).

regather(Peer,#{agent := Agent}=Path) ->
    Next=unavailable(Peer,Path),
    'Elixir.ExICE.ICEAgent':gather_candidates(Agent),
    (maps:without([local,pwd],Next))#{state := gathering,candidates := []}.

%% ICE checks detect a silent connected peer. Our deadline covers setup and
%% restart, where no successful pair exists for those checks to time out.
%% Repeated setup messages must not keep extending a stalled attempt.
arm_expiry(_,#{expiry := _}=Path) -> Path;
arm_expiry(Peer,#{agent := Agent}=Path) ->
    Path#{expiry => erlang:start_timer(?PENDING_MS,self(),{path_expired,Peer,Agent})}.
cancel_expiry(Path) ->
    case maps:take(expiry,Path) of
        {Ref,Next} -> erlang:cancel_timer(Ref),Next;
        error -> Path
    end.
unavailable(Peer,Path) ->
    ets:delete(table(),Peer),ets:insert(table(),{{setup,Peer},true}),
    [notify_session({path_down,Peer}) || maps:get(neighbour,Path,false),maps:get(state,Path)=:=connected],
    arm_expiry(Peer,clear_route(Peer,Path)).

promise(Peer,#{local := U,pwd := P,candidates := Cs}=Path) ->
    Numbered=maps:from_list([{integer_to_binary(N),C} || {N,C} <- lists:zip(lists:seq(1,length(Cs)),Cs)]),
    To=case maps:get(remote,Path,undefined) of {R,_} -> R;undefined -> null end,
    (swarm_settings:component(network_events)):path(Peer,#{<<"ufrag">> => U,<<"pwd">> => P,<<"candidates">> => Numbered,<<"to">> => To},maps:get(via,Path)).

%% Gathering ends with this side's promise. The agent may connect before
%% that (the controlled side takes an offer while it still gathers), so it
%% depends only on whether this side's credentials are known yet.
%% A bounded promise must retain NAT/relay candidates gathered after hosts.
%% Otherwise eight local interfaces can hide the only Internet-reachable path.
event(Peer,{new_candidate,C},#{candidates := Cs}=Path,S) when not is_map_key(local,Path),byte_size(C)=<256 ->
    put_path(Peer,Path#{candidates := candidates([C|Cs])},S);
event(Peer,{gathering_state_change,complete},#{agent := Agent,state := State}=Path,S) when not is_map_key(local,Path) ->
    %% A socket failure can stop the agent between gathering and this call.
    try swarm_stall:measure({'Elixir.ExICE.ICEAgent',get_local_credentials,1},
        fun() -> 'Elixir.ExICE.ICEAgent':get_local_credentials(Agent) end) of
        {ok,U,P} ->
            Next=Path#{local => U,pwd => P,state := case State of connected -> connected;_ -> checking end},
            promise(Peer,Next),
            put_path(Peer,Next,S)
    catch exit:_ -> failed(Peer,S) end;
event(Peer,{connection_state_change,State},#{agent := Agent,state := Was}=Path,S) when State=:=connected;State=:=completed ->
    ets:insert(table(),{Peer,Agent}),ets:delete(table(),{setup,Peer}),
    Neighbour=maps:get(neighbour,Path),
    [notify_session(case Neighbour of true -> {path_restored,Peer};false -> {path_up,Peer,maps:get(via,Path)} end)
        || Was=/=connected],
    [greet(Peer) || Was=/=connected,maps:get(neighbour,Path)],
    Ready=case Neighbour of true -> cancel_expiry(Path);false -> Path end,
    Connected=(maps:remove(route_refresh,Ready))#{state := connected},
    put_path(Peer,refresh_route(Peer,Connected,erlang:monotonic_time(millisecond)),S);
event(Peer,{connection_state_change,State},_,S) when State=:=failed;State=:=closed ->
    failed(Peer,S);
%% Checking again (an ICE restart): nothing can be sent until it connects.
event(Peer,{connection_state_change,_},#{state := connected}=Path,S) ->
    put_path(Peer,(unavailable(Peer,Path))#{state := checking},S);
%% Data stays on the ICE datagram path.
event(Peer,{data,Sealed},#{agent := Agent,state := State,received := N}=Path,S) ->
    (swarm_settings:component(network_events)):datagram(Peer,Sealed),
    Next=case State of
        connected ->
            ets:insert(table(),{Peer,Agent}),
            %% A selected pair can change without a new connection-state event.
            refresh_route(Peer,Path,erlang:monotonic_time(millisecond));
        _ -> Path
    end,
    put_path(Peer,Next#{received := N+1},S);
event(_,_,_,S) -> S.

%% This selects what fits the signalling packet, not ICE's pair preference;
%% ExICE retains each candidate's original priority for connectivity checks.
candidates(Cs) ->
    Ranked=lists:sort([{candidate_rank(C),C} || C <- lists:usort(Cs)]),
    {Chosen,_}=lists:foldl(fun({_,C},{Acc,Bytes}) ->
        case length(Acc)<?CANDIDATES andalso Bytes+byte_size(C)=<?CANDIDATE_BYTES of
            true -> {[C|Acc],Bytes+byte_size(C)};
            false -> {Acc,Bytes}
        end
    end,{[],0},Ranked),
    lists:reverse(Chosen).
candidate_rank(C) ->
    {ok,#{type := Type,address := Address,priority := Priority}}='Elixir.ExICE.Candidate':unmarshal(C),
    Rank=case {Type,Address} of
        {relay,_} -> 0;
        {srflx,_} -> 1;
        {prflx,_} -> 1;
        %% Link-local IPv6 pairs only with link-local IPv6 (RFC 8445 6.1.2.2).
        %% Keep usable IPv4/global IPv6 hosts before extra link-local interfaces.
        {host,{First,_,_,_,_,_,_,_}} when First band 16#FFC0 =:= 16#FE80 -> 3;
        {host,_} -> 2
    end,
    {Rank,-Priority}.

put_path(Peer,Path,#{paths := Paths}=S) -> S#{paths := Paths#{Peer => Path}}.
notify_session(Message) -> (swarm_settings:component(network_events)):notify_session(Message).
greet(Peer) -> (swarm_settings:component(network_events)):greet(Peer).

ice_options() ->
    Options=swarm_settings:app(direct_ice_options,[]),
    case swarm_local_ip:address() of
        undefined -> Options;
        _ -> [{if_discovery_module,swarm_local_ip}|proplists:delete(if_discovery_module,Options)]
    end.

%% The same STUN and TURN servers the audio engine uses (ba_stream_ice). A
%% relay carries the path when the network allows no direct one; it is offered
%% only when Peer needs it (swarm_reception_sup:relay_needed/1).
ice_servers(Peer) ->
    [#{urls => U} || U <- swarm_settings:app(direct_stun_urls,[])]++
    [#{urls => <<"turn:",(unicode:characters_to_binary(H))/binary,":",(integer_to_binary(P))/binary,"?transport=udp">>,
       username => U,credential => W}
     || #{host := H,port := P,username := U,password := W} <- swarm_reception_sup:turn_servers(Peer)].

table() -> swarm_session_scope:table(?MODULE).
