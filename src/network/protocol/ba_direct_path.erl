%% The OTP layer's direct paths to neighbours (PLAN 4c step 1): one ICE agent
%% (ex_ice, pure BEAM) per neighbour, carrying the gossip exchange as plain
%% datagrams. Nothing here retransmits river records; the audio engine is not
%% involved.
%%
%% Each side promises its path to the neighbour as gossip (topic `path`,
%% addressed to it): its ICE credentials and candidates, and which of the
%% neighbour's agents they answer (`to`). Gossip keeps only the newest promise,
%% so an old setup cannot come back. Until the path is connected, the gossip
%% carrying it goes through Reception.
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
%% that the neighbour's side works. A datagram is handed to ba_gossip.
%%
%% Paths follow the gossip neighbours (neighbours/1): new ones are opened, ones
%% no longer listed are closed. A failed path stays closed until the neighbour
%% list names that Device again or the neighbour offers a new path.
-module(ba_direct_path).
-behaviour(gen_server).
-export([start_link/0,neighbours/1,send/2,connected/0,connected/1,setting_up/1,setup/2,status/0,network_changed/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2]).
-ifdef(TEST).
-export([answer/3]).
-endif.
%% A path promise fits one datagram: at most this many candidates, and at
%% most ?CANDIDATE_BYTES of them in all (ba_gossip checks the same).
-define(CANDIDATES,8).
-define(CANDIDATE_BYTES,640).
%% The largest datagram that crosses networks without IP fragmentation.
-define(DATAGRAM,1200).

start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).

%% From gossip: the neighbours to keep paths to.
neighbours(Peers) -> cast({neighbours,Peers}).
%% From gossip: a neighbour's newest path promise to this Device.
setup(Peer,Value) -> cast({setup,Peer,Value}).
%% ok when a connected path took the sealed packet; {error, no_path}, or
%% {error, too_large} for a packet that would need IP fragmentation.
send(Peer,Sealed) when byte_size(Sealed) > ?DATAGRAM -> _=Peer,{error,too_large};
send(Peer,Sealed) ->
    try ets:lookup(table(),Peer) of
        [{Peer,Agent}] -> 'Elixir.ExICE.ICEAgent':send_data(Agent,Sealed);
        _ -> {error,no_path}
    catch error:badarg -> {error,no_path}  % no direct paths in this Session scope
    end.
status() -> gen_server:call(ba_session_scope:ref(?MODULE),status).
%% This Device's network path changed (the host saw it): every path is set up
%% again at once, in every Session, instead of waiting for ICE to fail.
network_changed() -> [gen_server:cast(P,network_changed) || P <- ba_session_scope:all(?MODULE)],ok.
%% Every Device this side has a connected path to, whichever side chose it:
%% the river's neighbours, so a Device nobody chose still hears (a local read).
connected() -> try ets:select(table(),[{{'$1','_'},[{is_binary,'$1'}],['$1']}]) catch error:badarg -> [] end.
%% Whether this side's path to Peer is connected now (a local read, no call).
connected(Peer) -> try ets:member(table(),Peer) catch error:badarg -> false end.
%% Whether this side's first path to Peer is still being set up (never yet
%% connected): the first connection, which Reception carries meanwhile.
setting_up(Peer) -> try ets:member(table(),{setup,Peer}) catch error:badarg -> false end.
cast(Message) -> gen_server:cast(ba_session_scope:ref(?MODULE),Message).

%% What a setup from a neighbour means for this side's path to it:
%% take (set the remote credentials), restart (controller only) or ignore.
%% A controlled side that starts over (its network changed) sends new
%% credentials that answer nothing (`to` null): the controller restarts and
%% offers once more.
answer(_,#{remote := {U,_}},#{<<"ufrag">> := U}) -> ignore;
answer(controlled,_,_) -> take;
answer(controlling,#{local := L}=Path,#{<<"to">> := L}) ->
    case maps:is_key(remote,Path) of false -> take;true -> restart end;
answer(controlling,#{remote := _},#{<<"to">> := null}) -> restart;
answer(controlling,_,_) -> ignore.

init([]) ->
    process_flag(trap_exit,true),
    ba_session_scope:new_table(?MODULE,[named_table,protected,set,{read_concurrency,true}]),
    {Pub,_}=ba_authentication:identity(),
    {ok,#{id => binary:encode_hex(Pub),paths => #{},agents => #{},failed => [],neighbours => []}}.

%% #{Peer => #{state, received}}: received counts datagrams that came on the path.
handle_call(status,_,#{paths := Paths}=S) ->
    {reply,maps:map(fun(_,P) -> maps:with([state,received],P) end,Paths),S};
handle_call(_,_,S) -> {reply,{error,unsupported},S}.

handle_cast({neighbours,Peers},#{neighbours := Previous,failed := Failed}=S) ->
    %% Local fanout does not own inbound-only links. Unrelated view updates
    %% must not close a path that another Device selected for its fanout.
    Gone=Previous--Peers,
    Opened=lists:foldl(fun open/2,lists:foldl(fun close/2,S,Gone),[P || P <- Peers,not lists:member(P,Failed)]),
    {noreply,Opened#{failed := [P || P <- Failed,lists:member(P,Peers)],neighbours := Peers}};
%% A new network: the controlling side offers again; the controlled side
%% restarts and tells the controller its new credentials, which makes the
%% controller offer again (answer/3). Paths that failed open afresh.
handle_cast(network_changed,#{paths := Paths,failed := Failed,neighbours := Peers}=S) ->
    logger:notice("Direct paths: network changed; setting up again"),
    Restarted=maps:fold(fun(Peer,Path,Acc) -> renew(Peer,Path,role(Peer,Acc),Acc) end,S,Paths),
    {noreply,lists:foldl(fun open/2,Restarted#{failed := []},[P || P <- Failed,lists:member(P,Peers)])};
handle_cast({setup,Peer,Value},#{failed := Failed}=S0) ->
    S=open(Peer,S0#{failed := lists:delete(Peer,Failed)}),
    Path=maps:get(Peer,maps:get(paths,S)),
    {noreply,case answer(role(Peer,S),Path,Value) of
        ignore -> S;
        take -> remote(Peer,Path,Value,S);
        restart -> restart(Peer,Path,S)
    end};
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
role(Peer,#{id := Id}) -> case Id<Peer of true -> controlling;false -> controlled end.

open(Peer,#{paths := Paths,agents := Agents}=S) ->
    case maps:is_key(Peer,Paths) of
        true -> S;
        false ->
            {ok,Agent}='Elixir.ExICE.ICEAgent':start_link([{role,role(Peer,S)},{ice_servers,ice_servers()}|ba_settings:app(direct_ice_options,[])]),
            'Elixir.ExICE.ICEAgent':gather_candidates(Agent),
            ets:insert(table(),{{setup,Peer},true}),
            S#{paths := Paths#{Peer => #{agent => Agent,state => gathering,candidates => [],received => 0}},
               agents := Agents#{Agent => Peer}}
    end.

close(Peer,#{paths := Paths,agents := Agents}=S) ->
    case maps:take(Peer,Paths) of
        {#{agent := Agent},Rest} ->
            unlink(Agent),stop(Agent),
            ets:delete(table(),Peer),ets:delete(table(),{setup,Peer}),
            S#{paths := Rest,agents := maps:remove(Agent,Agents)};
        error -> S
    end.

failed(Peer,#{failed := Failed}=S) ->
    logger:notice("Direct path to ~ts failed; river records skip this path",[binary:part(Peer,0,12)]),
    (close(Peer,S))#{failed := lists:usort([Peer|Failed])}.

%% The neighbour's credentials and candidates. An agent that already had remote
%% credentials restarts (ex_ice) and gathers again, then answers.
remote(Peer,#{agent := Agent}=Path,#{<<"ufrag">> := U,<<"pwd">> := P,<<"candidates">> := Cs},S) ->
    Restarts=maps:is_key(remote,Path),
    'Elixir.ExICE.ICEAgent':set_remote_credentials(Agent,U,P),
    [ 'Elixir.ExICE.ICEAgent':add_remote_candidate(Agent,C) || C <- maps:values(Cs)],
    'Elixir.ExICE.ICEAgent':end_of_candidates(Agent),
    Next=Path#{remote => {U,P}},
    case Restarts of
        true -> put_path(Peer,regather(Peer,Next),S);
        false ->
            %% Its answer now names these credentials.
            [promise(Peer,Next) || maps:is_key(local,Next)],
            put_path(Peer,Next,S)
    end.

%% This side's network changed: as controller a new offer; as controlled a
%% fresh agent, whose credentials (answering nothing) make the controller
%% offer again (answer/3).
renew(Peer,Path,controlling,S) -> restart(Peer,Path,S);
renew(Peer,_,controlled,S) -> open(Peer,close(Peer,S)).

%% The controller's new offer after the other side restarted.
restart(Peer,#{agent := Agent}=Path,S) ->
    'Elixir.ExICE.ICEAgent':restart(Agent),
    put_path(Peer,regather(Peer,maps:remove(remote,Path)),S).

regather(Peer,#{agent := Agent}=Path) ->
    ets:delete(table(),Peer),
    'Elixir.ExICE.ICEAgent':gather_candidates(Agent),
    (maps:without([local,pwd],Path))#{state := gathering,candidates := []}.

promise(Peer,#{local := U,pwd := P,candidates := Cs}=Path) ->
    Numbered=maps:from_list([{integer_to_binary(N),C} || {N,C} <- lists:zip(lists:seq(1,length(Cs)),Cs)]),
    To=case maps:get(remote,Path,undefined) of {R,_} -> R;undefined -> null end,
    ba_gossip:promise(Peer,<<"path">>,#{<<"ufrag">> => U,<<"pwd">> => P,<<"candidates">> => Numbered,<<"to">> => To}).

%% Gathering ends with this side's promise. The agent may connect before
%% that (the controlled side takes an offer while it still gathers), so it
%% depends only on whether this side's credentials are known yet.
%% Candidates in the order gathered (host first), while they fit the promise.
event(Peer,{new_candidate,C},#{candidates := Cs}=Path,S) when not is_map_key(local,Path),length(Cs)<?CANDIDATES,byte_size(C)=<256 ->
    case lists:sum([byte_size(X) || X <- [C|Cs]])=<?CANDIDATE_BYTES of
        true -> put_path(Peer,Path#{candidates := Cs++[C]},S);
        false -> S
    end;
event(Peer,{gathering_state_change,complete},#{agent := Agent,state := State}=Path,S) when not is_map_key(local,Path) ->
    {ok,U,P}='Elixir.ExICE.ICEAgent':get_local_credentials(Agent),
    Next=Path#{local => U,pwd => P,state := case State of connected -> connected;_ -> checking end},
    promise(Peer,Next),
    put_path(Peer,Next,S);
event(Peer,{connection_state_change,State},#{agent := Agent,state := Was}=Path,S) when State=:=connected;State=:=completed ->
    ets:insert(table(),{Peer,Agent}),ets:delete(table(),{setup,Peer}),
    %% Newly connected: gossip greets the neighbour with what it keeps.
    [Gossip ! {path_connected,Peer} || Was=/=connected,Gossip <- [ba_session_scope:whereis(ba_gossip)],is_pid(Gossip)],
    put_path(Peer,Path#{state := connected},S);
event(Peer,{connection_state_change,State},_,S) when State=:=failed;State=:=closed ->
    failed(Peer,S);
%% Checking again (an ICE restart): nothing can be sent until it connects.
event(Peer,{connection_state_change,_},#{state := connected}=Path,S) ->
    ets:delete(table(),Peer),
    put_path(Peer,Path#{state := checking},S);
%% Data stays on the ICE datagram path.
event(Peer,{data,Sealed},#{agent := Agent,state := State,received := N}=Path,S) ->
    case ba_session_scope:whereis(ba_gossip) of
        undefined -> ok;
        Gossip -> Gossip ! {datagram,Peer,Sealed}
    end,
    [ets:insert(table(),{Peer,Agent}) || State=:=connected],
    put_path(Peer,Path#{received := N+1},S);
event(_,_,_,S) -> S.

put_path(Peer,Path,#{paths := Paths}=S) -> S#{paths := Paths#{Peer => Path}}.

%% The same STUN servers the audio engine uses.
ice_servers() -> [#{urls => U} || U <- ba_settings:app(direct_stun_urls,[])].

table() -> ba_session_scope:table(?MODULE).
