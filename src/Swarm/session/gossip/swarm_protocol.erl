%% A single signed offer per neighbour. Only the initiator keeps temporary state.
-module(swarm_protocol).
-export([select/2,valid/1,validate_offer/2,start/5,received/3,timeout/2,closed/2]).

valid(#{<<"id">> := Id,<<"protocol">> := Name}=V) when map_size(V)=:=3 ->
    true=swarm_hex:valid(Id,32),
    case V of
        #{<<"versions">> := Vs} -> validate_offer(Name,Vs);
        #{<<"selected">> := N} ->
            true=N=:=0 orelse version(N),validate_name(Name)
    end.

validate_offer(Name,Vs) when is_list(Vs),length(Vs)>0,length(Vs)=<8 ->
    Vs=lists:usort(Vs),true=lists:all(fun version/1,Vs),
    validate_name(Name).

validate_name(Name) when is_binary(Name),byte_size(Name)=<64 ->
    match=re:run(Name,<<"^/[a-z0-9._-]+(?:/[a-z0-9._-]+)*$">>,[{capture,none},dollar_endonly]),ok.

version(N) -> is_integer(N) andalso N>=1 andalso N=<65535.

start(Name,Vs,Ms,From,S) ->
    Active=maps:get(negotiations,S,#{}),
    case swarm_direct_path:connected() of
        [] -> {reply,#{},S};
        _ when map_size(Active)>=16 -> {reply,{error,busy},S};
        Peers ->
            Id=swarm_hex:random(16),
            Offer=#{<<"id">> => Id,<<"protocol">> => Name,<<"versions">> => Vs},
            Started=erlang:monotonic_time(millisecond),
            Timer=erlang:send_after(Ms,self(),{protocol_timeout,Id}),
            [send(P,Offer,S) || P <- Peers],
            Q=#{started => Started,from => From,timer => Timer,name => Name,versions => Vs,
                pending => Peers,answers => #{}},
            {noreply,S#{negotiations => Active#{Id => Q}}}
    end.

send(P,V,S) -> swarm_gossip_server:send_neighbour(P,<<"protocol">>,V,S).

select(Name,Vs) ->
    Local=lists:append([maps:get(Name,M:protocols(),[]) || M <- swarm_settings:component(protocols)]),
    lists:max([0|[V || V <- Vs,lists:member(V,Local)]]).

received(P,#{<<"versions">> := Vs,<<"protocol">> := Name}=Offer,S) ->
    N=select(Name,Vs),
    send(P,(maps:remove(<<"versions">>,Offer))#{<<"selected">> => N},S),S;
received(P,#{<<"id">> := Id,<<"protocol">> := Name,<<"selected">> := N},S) ->
    case maps:find(Id,maps:get(negotiations,S,#{})) of
        {ok,#{name := Name,versions := Vs,pending := Ps,answers := A}=Q} ->
            case lists:member(P,Ps) andalso (N=:=0 orelse lists:member(N,Vs)) of
                true ->
                    swarm_neighbour_health:observe(P,erlang:monotonic_time(millisecond)-maps:get(started,Q)),
                    update(Id,Q#{pending := lists:delete(P,Ps),answers := A#{P => N}},S);
                false -> S
            end;
        _ -> S
    end.

closed(P,S) ->
    swarm_neighbour_health:forget(P),
    maps:fold(fun(Id,#{pending := Ps,answers := A}=Q,Acc) ->
        update(Id,Q#{pending := lists:delete(P,Ps),answers := maps:remove(P,A)},Acc)
    end,S,maps:get(negotiations,S,#{})).

timeout(Id,S) ->
    case maps:find(Id,maps:get(negotiations,S,#{})) of
        {ok,#{pending := Ps,answers := A}=Q} ->
            [swarm_neighbour_health:observe(P,timeout) || P <- Ps],
            update(Id,Q#{pending := [],answers := maps:merge(A,maps:from_keys(Ps,unknown))},S);
        error -> S
    end.

update(Id,#{pending := [],from := From,timer := T,answers := A},#{negotiations := Active}=S) ->
    erlang:cancel_timer(T),gen_server:reply(From,A),S#{negotiations := maps:remove(Id,Active)};
update(Id,Q,#{negotiations := Active}=S) ->
    S#{negotiations := Active#{Id := Q}}.
