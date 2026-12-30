%% One link to a peer: the ICE agent (ex_ice, pure BEAM) and what both sides
%% know about connecting it. This is the only module that knows ICE. It is not
%% a process: the caller owns the agent, gets its messages and keeps the link.
%% A packet is sent from the caller's own process straight to the agent.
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
%% A link sends only while its own agent is connected: ex_ice silently drops
%% data in any other state, and a datagram arriving proves only that the other
%% side works.
-module(swarm_link).
-export([open/2,close/1,handle/1,connected/1,accept/2,setup/1,message/1,event/2,
         send/2,status/1,diagnostics/1,route/1]).
-ifdef(TEST).
-export([answer/3,candidates/1,selected_route/1]).
-endif.
%% A setup fits one datagram: at most this many candidates, and at most
%% ?CANDIDATE_BYTES of them in all (swarm_gossip checks the same).
-define(CANDIDATES,8).
-define(CANDIDATE_BYTES,640).
%% A setup waits this long for STUN and TURN servers, then goes with the
%% candidates found so far. Gathering has no limit of its own (ex_ice resolves
%% server names in the agent), and the other side gives up after 12 s. A silent
%% server alone ends gathering within about 3 s.
-define(GATHER_MS,4000).
-define(ICE,'Elixir.ExICE.ICEAgent').

%% Starts connecting: the caller is linked to the agent and gets its messages.
open(Role,Servers) ->
    {ok,Agent}=swarm_ice_agent:start_link([{role,Role},{ice_servers,Servers}|options()]),
    gather(#{agent => Agent,role => Role,state => gathering,candidates => []}).

%% The credentials are read first: the agent may be too busy to answer later.
gather(#{agent := Agent}=Link) ->
    Known=try swarm_stall:measure({?ICE,get_local_credentials,1},
        fun() -> ?ICE:get_local_credentials(Agent) end) of
        {ok,U,P} -> Link#{credentials => {U,P}}
    catch exit:_ -> maps:remove(credentials,Link) end,
    ?ICE:gather_candidates(Agent),
    Round=make_ref(),
    erlang:send_after(?GATHER_MS,self(),{ex_ice,Agent,{gather_deadline,Round}}),
    Known#{round => Round}.

close(#{agent := Agent}) ->
    unlink(Agent),
    try swarm_stall:measure({?ICE,stop,1},fun() -> ?ICE:stop(Agent) end) catch exit:_ -> ok end.

%% What send/2, diagnostics/1 and route/1 take, and what messages and exits name.
handle(#{agent := Agent}) -> Agent.
connected(#{state := State}) -> State=:=connected.

send(Agent,Packet) -> ?ICE:send_data(Agent,Packet).

%% This side's setup for the peer, once its credentials are known.
setup(#{local := U,pwd := P,candidates := Cs}=Link) ->
    Numbered=maps:from_list([{integer_to_binary(N),C} || {N,C} <- lists:zip(lists:seq(1,length(Cs)),Cs)]),
    To=case maps:get(remote,Link,undefined) of {R,_} -> R;undefined -> null end,
    {ok,#{<<"ufrag">> => U,<<"pwd">> => P,<<"candidates">> => Numbered,<<"to">> => To}};
setup(_) -> none.

%% The peer's newest setup. `ignore`: nothing to do. `send`: give the peer this
%% side's setup, if there is one yet. `restarted`: the link starts over and is
%% not connected; its new setup follows as a `ready` event.
accept(Value,#{role := Role}=Link) ->
    case answer(Role,Link,Value) of
        ignore -> {ignore,Link};
        offer -> {send,Link};
        take -> take(Value,Link);
        restart -> restart(Link)
    end.

%% take (set the remote credentials), restart or offer (controller only), or ignore.
%% A controlled side that starts over (its network changed) sends new
%% credentials that answer nothing (`to` null): the controller restarts and
%% offers once more. One still waiting for its first answer sends its offer
%% again: the side that started over never saw it.
answer(_,#{remote := {U,_}},#{<<"ufrag">> := U}) -> ignore;
answer(controlled,_,_) -> take;
answer(controlling,#{local := L}=Link,#{<<"to">> := L}) ->
    case maps:is_key(remote,Link) of false -> take;true -> restart end;
answer(controlling,#{remote := _},#{<<"to">> := null}) -> restart;
answer(controlling,#{local := _},#{<<"to">> := null}) -> offer;
answer(controlling,_,_) -> ignore.

%% The peer's credentials and candidates. An agent that already had remote
%% credentials restarts (ex_ice) and gathers again, then answers.
take(#{<<"ufrag">> := U,<<"pwd">> := P,<<"candidates">> := Cs},#{agent := Agent}=Link) ->
    ?ICE:set_remote_credentials(Agent,U,P),
    [?ICE:add_remote_candidate(Agent,C) || C <- maps:values(Cs)],
    ?ICE:end_of_candidates(Agent),
    Next=Link#{remote => {U,P},remote_candidates => map_size(Cs)},
    case maps:is_key(remote,Link) of
        true -> {restarted,regather(Next)};
        false -> {send,Next}  % the answer now names these credentials
    end.

%% The controller's new offer after the other side restarted.
restart(#{agent := Agent}=Link) ->
    ?ICE:restart(Agent),
    {restarted,regather(maps:without([remote,remote_candidates],Link))}.

regather(Link) ->
    gather((maps:without([local,pwd],Link))#{state := gathering,candidates := []}).

%% An agent's message to its owner, as {Handle,Event}.
message({ex_ice,Agent,Event}) -> {Agent,Event};
message(_) -> none.

%% What an event means to the owner:
%%   ready          this side's setup is known: give it to the peer
%%   up             the link is connected (it may have been already)
%%   down           it was connected and is checking again
%%   failed         it cannot recover; close it
%%   {data,Packet}  a packet from the peer
%%   ignore         nothing to act on
%% A setup must retain NAT/relay candidates gathered after hosts. Otherwise
%% eight local interfaces can hide the only Internet-reachable path.
event({new_candidate,C},#{candidates := Cs}=Link) when not is_map_key(local,Link),byte_size(C)=<256 ->
    {ignore,Link#{candidates := candidates([C|Cs])}};
%% Gathering ends with this side's setup. The agent may connect before that
%% (the controlled side takes an offer while it still gathers).
event({gathering_state_change,complete},Link) when not is_map_key(local,Link) -> ready(Link);
event({gather_deadline,Round},#{round := Round,candidates := [_|_]=Cs}=Link) when not is_map_key(local,Link) ->
    logger:notice("Link setup goes out before gathering finished, with ~b candidates",[length(Cs)]),
    ready(Link);
event({connection_state_change,State},Link) when State=:=connected;State=:=completed ->
    {up,Link#{state := connected}};
event({connection_state_change,State},Link) when State=:=failed;State=:=closed ->
    {failed,Link};
%% Checking again (an ICE restart): nothing can be sent until it connects.
event({connection_state_change,_},#{state := connected}=Link) -> {down,Link#{state := checking}};
event({data,Packet},Link) -> {{data,Packet},Link};
event(_,Link) -> {ignore,Link}.

ready(#{credentials := {U,P},state := State}=Link) ->
    {ready,Link#{local => U,pwd => P,state := case State of connected -> connected;_ -> checking end}};
%% The agent stopped or never answered: its owner sets up another.
ready(Link) -> {failed,Link}.

status(#{state := State}=Link) ->
    (maps:with([remote_candidates],Link))#{state => State,
        local_candidates => length(maps:get(candidates,Link,[])),
        local_ready => maps:is_key(local,Link),remote_ready => maps:is_key(remote,Link)}.

%% Reads the agent itself, so never call it from a packet handler.
diagnostics(Agent) -> swarm_ice_diagnostics:snapshot(Agent).

%% Whether packets go straight to the peer or through a relay.
%% ExICE 0.16.1's stats omit the selected pair ID, so inspect its local state.
route(Agent) -> try selected_route(sys:get_state(Agent,100)) catch exit:_ -> unknown end.

selected_route(#{ice_agent := #{selected_pair_id := Id,checklist := Pairs,
                              local_cands := Locals,remote_cands := Remotes}}) ->
    case maps:find(Id,Pairs) of
        {ok,#{local_cand_id := L,remote_cand_id := R}} ->
            case {maps:get(L,Locals,undefined),maps:get(R,Remotes,undefined)} of
                {#{base := #{type := relay}},_} -> server;
                {_,#{type := relay}} -> server;
                %% prflx: an address first learned from the peer's own check.
                {#{base := #{type := host,address := A}},#{type := RT,address := B}}
                        when RT=:=host; RT=:=prflx ->
                    host_route(A,B);
                {#{base := #{type := LT}},#{type := RT}}
                        when (LT=:=host orelse LT=:=srflx orelse LT=:=prflx),
                             (RT=:=host orelse RT=:=srflx orelse RT=:=prflx) -> direct;
                _ -> unknown
            end;
        _ -> unknown
    end;
selected_route(_) -> unknown.

%% A locality hint only. Do not equate every direct Internet path with a LAN.
host_route({A,B,C,_},{A,B,C,_}) when A=:=10; A=:=192,B=:=168;
                                      A=:=172,B>=16,B=<31; A=:=169,B=:=254 -> local;
host_route({A,B,C,D,_,_,_,_},{A,B,C,D,_,_,_,_}) when A=/=0 -> local;
host_route(_,_) -> direct.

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

options() ->
    Options=swarm_settings:app(direct_ice_options,[]),
    case swarm_local_ip:address() of
        undefined -> Options;
        _ -> [{if_discovery_module,swarm_local_ip}|proplists:delete(if_discovery_module,Options)]
    end.
