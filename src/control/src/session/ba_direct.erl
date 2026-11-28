%% The OTP layer's direct paths to neighbours (PLAN 4c step 1): one ICE agent
%% (ex_ice, pure BEAM) per neighbour, carrying the gossip exchange as plain
%% datagrams. Gossip repairs losses, so nothing here retransmits; the audio
%% engine is not involved.
%%
%% Reception carries only what it must: each side's ICE credentials and
%% candidates (a `path` Session request), until the path is connected. The
%% Device with the smaller ID controls the ICE checks. A datagram is the sealed
%% Session-control packet, handed to ba_session_control exactly as one that
%% came through Reception, so the same authentication applies; the path only
%% decides which neighbour it comes from.
%%
%% Paths follow the gossip neighbours (neighbours/1): new ones are opened,
%% ones no longer listed are closed. A failed path stays closed until the
%% neighbour list names that Device again; meanwhile gossip goes through
%% Reception.
-module(ba_direct).
-behaviour(gen_server).
-export([start_link/0,neighbours/1,send/2,execute/3,status/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2]).
-define(CANDIDATES,16).
%% The largest datagram that crosses networks without IP fragmentation.
-define(DATAGRAM,1200).

start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).

%% From gossip: the neighbours to keep paths to.
neighbours(Peers) -> gen_server:cast(ba_session_scope:ref(?MODULE),{neighbours,Peers}).
%% ok when a connected path took the sealed packet; {error, no_path}, or
%% {error, too_large} for a packet that would need IP fragmentation.
send(Peer,Sealed) when byte_size(Sealed) > ?DATAGRAM -> _=Peer,{error,too_large};
send(Peer,Sealed) ->
    try ets:lookup(table(),Peer) of
        [{Peer,Agent}] -> 'Elixir.ExICE.ICEAgent':send_data(Agent,Sealed);
        _ -> {error,no_path}
    catch error:badarg -> {error,no_path}  % no direct paths in this Session scope
    end.
%% Executor of `path` Session requests (ba_device_request): a neighbour's ICE setup.
execute(Peer,Payload,_Context) -> gen_server:cast(ba_session_scope:ref(?MODULE),{setup,Peer,Payload}).
status() -> gen_server:call(ba_session_scope:ref(?MODULE),status).

init([]) ->
    process_flag(trap_exit,true),
    ba_session_scope:new_table(?MODULE,[named_table,protected,set,{read_concurrency,true}]),
    {Pub,_}=ba_device_store:identity(),
    {ok,#{id => binary:encode_hex(Pub),paths => #{},agents => #{},failed => []}}.

%% #{Peer => #{state, received}}: received counts datagrams that came on the path.
handle_call(status,_,#{paths := Paths}=S) ->
    {reply,maps:map(fun(_,P) -> maps:with([state,received],P) end,Paths),S};
handle_call(_,_,S) -> {reply,{error,unsupported},S}.

handle_cast({neighbours,Peers},#{paths := Paths,failed := Failed}=S) ->
    Gone=maps:keys(Paths)--Peers,
    Opened=lists:foldl(fun open/2,lists:foldl(fun close/2,S,Gone),[P || P <- Peers,not lists:member(P,Failed)]),
    {noreply,Opened#{failed := [P || P <- Failed,lists:member(P,Peers)]}};
handle_cast({setup,Peer,#{<<"ufrag">> := Ufrag,<<"pwd">> := Pwd,<<"candidates">> := Candidates}},S0) ->
    %% New credentials from a neighbour that already had a path: it restarted
    %% or began a new ICE session, and the old path leads nowhere. Start a
    %% fresh one rather than send gossip into the old.
    S=case maps:find(Peer,maps:get(paths,S0)) of
        {ok,#{remote := {U,P}}} when {U,P}=/={Ufrag,Pwd} -> open(Peer,close(Peer,S0));
        _ -> open(Peer,S0)
    end,
    #{agent := Agent}=Path=maps:get(Peer,maps:get(paths,S)),
    case maps:get(remote,Path,undefined) of
        {Ufrag,Pwd} -> {noreply,S};  % the same setup again
        _ ->
            'Elixir.ExICE.ICEAgent':set_remote_credentials(Agent,Ufrag,Pwd),
            [ 'Elixir.ExICE.ICEAgent':add_remote_candidate(Agent,C) || C <- maps:values(Candidates)],
            'Elixir.ExICE.ICEAgent':end_of_candidates(Agent),
            {noreply,put_path(Peer,Path#{remote => {Ufrag,Pwd}},S)}
    end;
handle_cast(_,S) -> {noreply,S}.

handle_info({ex_ice,Agent,Event},#{agents := Agents}=S) ->
    case maps:find(Agent,Agents) of
        {ok,Peer} -> {noreply,event(Peer,Event,maps:get(Peer,maps:get(paths,S)),S)};
        error -> {noreply,S}
    end;
handle_info({'EXIT',Agent,_},#{agents := Agents}=S) ->
    case maps:find(Agent,Agents) of
        {ok,Peer} -> {noreply,failed(Peer,S)};
        error -> {noreply,S}
    end;
handle_info(_,S) -> {noreply,S}.

terminate(_,#{agents := Agents}) ->
    [stop(A) || A <- maps:keys(Agents)],ok.
stop(Agent) -> try 'Elixir.ExICE.ICEAgent':stop(Agent) catch exit:_ -> ok end.

%% ---- Paths ------------------------------------------------------------------------
open(Peer,#{id := Id,paths := Paths,agents := Agents}=S) ->
    case maps:is_key(Peer,Paths) of
        true -> S;
        false ->
            Role=case Id<Peer of true -> controlling;false -> controlled end,
            {ok,Agent}='Elixir.ExICE.ICEAgent':start_link([{role,Role},{ice_servers,ice_servers()}]),
            'Elixir.ExICE.ICEAgent':gather_candidates(Agent),
            S#{paths := Paths#{Peer => #{agent => Agent,state => gathering,candidates => [],received => 0}},
               agents := Agents#{Agent => Peer}}
    end.

close(Peer,#{paths := Paths,agents := Agents}=S) ->
    case maps:take(Peer,Paths) of
        {#{agent := Agent},Rest} ->
            unlink(Agent),stop(Agent),
            ets:delete(table(),Peer),
            S#{paths := Rest,agents := maps:remove(Agent,Agents)};
        error -> S
    end.

failed(Peer,#{failed := Failed}=S) ->
    logger:notice("Direct path to ~ts failed; gossip goes through Reception",[binary:part(Peer,0,12)]),
    (close(Peer,S))#{failed := lists:usort([Peer|Failed])}.

event(Peer,{new_candidate,C},#{candidates := Cs}=Path,S) when length(Cs)<?CANDIDATES ->
    put_path(Peer,Path#{candidates := Cs++[C]},S);
event(Peer,{gathering_state_change,complete},#{agent := Agent,candidates := Cs}=Path,S) ->
    %% The one message Reception carries for this path.
    {ok,Ufrag,Pwd}='Elixir.ExICE.ICEAgent':get_local_credentials(Agent),
    Numbered=maps:from_list([{integer_to_binary(N),C} || {N,C} <- lists:zip(lists:seq(1,length(Cs)),Cs)]),
    ba_session_control:session_request([Peer],#{<<"kind">> => <<"path">>,<<"ufrag">> => Ufrag,<<"pwd">> => Pwd,
        <<"candidates">> => Numbered}),
    put_path(Peer,Path#{state := checking},S);
event(Peer,{connection_state_change,State},#{agent := Agent}=Path,S) when State=:=connected;State=:=completed ->
    ets:insert(table(),{Peer,Agent}),
    put_path(Peer,Path#{state := connected},S);
event(Peer,{connection_state_change,State},_,S) when State=:=failed;State=:=closed ->
    failed(Peer,S);
%% A datagram on a path still "checking" proves the pair works (RFC 8445
%% allows data on any valid pair), so the path counts as connected.
event(Peer,{data,_}=Data,#{state := checking,agent := Agent}=Path,S) ->
    ets:insert(table(),{Peer,Agent}),
    event(Peer,Data,Path#{state := connected},S);
event(Peer,{data,Sealed},#{received := N}=Path,S) ->
    %% Gossip first; it hands Session-control packets on to ba_session_control.
    case ba_session_scope:whereis(ba_session_gossip) of
        undefined -> ok;
        Gossip -> Gossip ! {datagram,Peer,Sealed}
    end,
    put_path(Peer,Path#{received := N+1},S);
event(_,_,_,S) -> S.

put_path(Peer,Path,#{paths := Paths}=S) -> S#{paths := Paths#{Peer => Path}}.

%% The same STUN servers the audio engine uses.
ice_servers() -> [#{urls => U} || U <- ba_settings:app(direct_stun_urls,[])].

table() -> ba_session_scope:table(?MODULE).
