%% Local and remote reads share the application's consent policy.
-module(swarm_inspection).
-export([ask/2,ask/3,network_state/1,valid_joins/1,joins/2,check_joins/2,chunk_size/0,validate_reply/1,version/1]).
-define(MAX,8192).
-define(ASK_MS,8000).
chunk_size() -> ?MAX.
%% Read a Device, this one or another. Both go through answer_read/2, here or there.
ask(Device,Read) -> ask(Device,Read,?ASK_MS).
ask(Device,Read,Timeout) ->
    Provider=swarm_settings:component(private_reads),
    ok=Provider:valid_read(Read),
    case swarm_authentication:device_id() of
        Device -> Provider:answer_read(Read,<<"local">>);
        _ when Timeout>0 -> swarm_reads:read(Device,Read,Timeout);
        _ -> {error,timeout}
    end.

%% Copy only the permitted network fields from the supplied Device snapshot.
network_state(S) ->
    #{device => maps:get(device,S),device_name => maps:get(device_name,S),
      observed_at_ms => erlang:system_time(millisecond),
      session => maps:with([state,session,neighbours,participants,neighbour_discovery,neighbour_search],maps:get(session,S,#{})),
      direct => swarm_direct_path:diagnostic_status(),excluded => maps:get(excluded,S,[])}.

valid_joins(#{<<"read">> := <<"joins">>,<<"before">> := B,<<"after_seq">> := A,<<"history_id">> := H}=R) when map_size(R)=:=4 ->
    true=swarm_json:count(B) andalso B>0 andalso swarm_json:count(A) andalso swarm_hex:valid(H,16),ok;
valid_joins(#{<<"read">> := <<"joins">>,<<"before">> := B}=R) when map_size(R)=:=2 ->
    true=swarm_json:count(B) andalso B>0,ok.

joins(#{<<"read">> := <<"joins">>,<<"before">> := Before}=Read,Peer) ->
    Scope=case Peer of <<"local">> -> all;_ -> swarm_session_scope:current() end,
    swarm_join_history:page(Scope,Before,maps:get(<<"after_seq">>,Read,0),maps:get(<<"history_id">>,Read,undefined)).

check_joins(#{<<"read">> := <<"joins">>,<<"before">> := Before,<<"after_seq">> := A,<<"history_id">> := H},#{<<"ok">> := V}) ->
    Expected=case maps:get(<<"history_id">>,V)=:=H of true -> A;false -> 0 end,
    true=maps:get(<<"after_seq">>,V)=:=Expected,
    ok=swarm_join_history:validate(V,Before),{ok,V};
check_joins(#{<<"read">> := <<"joins">>,<<"before">> := Before},#{<<"ok">> := V}) ->
    ok=swarm_join_history:validate(V,Before),{ok,V}.

validate_reply(P) ->
    swarm_json:exact(P,[<<"data">>,<<"next">>,<<"size">>,<<"version">>,<<"eof">>]),
    B=maps:get(<<"data">>,P),true=is_binary(B) andalso byte_size(B)=<4*((?MAX+2) div 3),
    true=byte_size(base64:decode(B))=< ?MAX,
    true=swarm_json:count(maps:get(<<"next">>,P)),true=swarm_json:count(maps:get(<<"size">>,P)),
    version(maps:get(<<"version">>,P)),true=is_boolean(maps:get(<<"eof">>,P)),ok.
version(V) -> true=is_binary(V) andalso byte_size(V)>0 andalso byte_size(V)=<32,ok.
