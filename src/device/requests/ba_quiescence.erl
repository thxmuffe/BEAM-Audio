%% A bounded session-wide request over the signed gossip river. Each author
%% answers once; an idle timeout or the deadline ends collection, never membership.
-module(ba_quiescence).
-behaviour(gen_server).
-export([start_link/0,collect/1,collect/3,collect/4,max_ms/0,request/3,answer/3,valid_request/1,valid_answer/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
-define(IDLE_MS,2000).
-define(MAX_MS,10000).
-define(LIMIT_MS,120000).

max_ms() -> ?LIMIT_MS.

start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).
collect(Kind) -> collect(Kind,?IDLE_MS,?MAX_MS).
collect(Kind,Idle,Max) -> collect(Kind,Idle,Max,infinity).
collect(Kind,Idle,Max,Limit) when is_integer(Idle),Idle>0,is_integer(Max),Max>0,Max=< ?LIMIT_MS ->
    Value=local_value(Kind),
    gen_server:call(ba_session_scope:ref(?MODULE),{collect,Kind,Value,Idle,Max,Limit},Max+2000).
request(_Author,Id,#{<<"kind">> := Kind,<<"expires_ms">> := Expires}) ->
    _=ba_session_scope:spawn(fun() ->
        try
            Value=local_value(Kind),
            case erlang:system_time(millisecond)<Expires of
                true -> ba_gossip:observe(session,<<"collect_answer:",Id/binary>>,Value#{<<"expires_ms">> => Expires});
                false -> ok
            end
        catch exit:_ -> ok end
    end),ok.

local_value(Kind) ->
    Caps=ba_session_device_handler:capabilities(false),
    Name=maps:get(<<"device_name">>,Caps),
    case Kind of
        <<"devices">> -> #{<<"name">> => Name};
        <<"monitor">> -> #{<<"name">> => Name,<<"capabilities">> => Caps}
    end.

answer(Author,Id,Value) -> gen_server:cast(ba_session_scope:ref(?MODULE),{answer,Author,Id,Value}).
valid_request(#{<<"kind">> := Kind,<<"expires_ms">> := End}=V)
        when map_size(V)=:=2,is_integer(End),End>0, (Kind=:= <<"devices">> orelse Kind=:= <<"monitor">>) -> ok.
valid_answer(#{<<"name">> := Name,<<"expires_ms">> := End}=V)
        when is_integer(End),End>0,is_binary(Name),byte_size(Name)>0,byte_size(Name)=<256 ->
    true=is_list(unicode:characters_to_list(Name)),
    case V of
        _ when map_size(V)=:=2 -> ok;
        #{<<"capabilities">> := #{<<"device_name">> := Name}=Caps} when map_size(V)=:=3 ->
            ok=ba_reads:validate_public_capabilities(Caps)
    end.

init([]) -> {ok,#{}}.
handle_call({collect,Kind,Value,Idle,MaxMs,Limit},From,S) when Kind=:= <<"devices">>; Kind=:= <<"monitor">> ->
    Id=binary:encode_hex(crypto:strong_rand_bytes(16)),
    {Public,_}=ba_authentication:identity(),
    Self=binary:encode_hex(Public),
    Now=erlang:monotonic_time(millisecond),
    Expires=erlang:system_time(millisecond)+MaxMs,
    Timer=erlang:start_timer(min(Idle,MaxMs),self(),{idle,Id}),
    Max=erlang:start_timer(MaxMs,self(),{deadline,Id}),
    ba_gossip:observe(session,<<"collect_request:",Id/binary>>,#{<<"kind">> => Kind,<<"expires_ms">> => Expires}),
    {noreply,S#{Id => #{from => From,kind => Kind,limit => Limit,rows => #{Self => row(Self,Value)},
                         timer => Timer,max => Max,idle => Idle,deadline => Now+MaxMs,expires => Expires}}};
handle_call(_,_,S) -> {reply,{error,unsupported},S}.

handle_cast({answer,Author,Id,#{<<"expires_ms">> := Expires}=Value},S) ->
    Now=erlang:monotonic_time(millisecond),
    case maps:find(Id,S) of
        {ok,#{rows := Rows,timer := Timer,idle := Idle,deadline := Deadline,expires := Expires,kind := Kind,limit := Limit}=C}
                when Now<Deadline,not is_map_key(Author,Rows) ->
            case (Kind=:= <<"monitor">>) =:= maps:is_key(<<"capabilities">>,Value) of
                true ->
                    Updated=Rows#{Author => row(Author,Value)},
                    case map_size(Updated)=:=Limit of
                        true -> finish(Id,S#{Id := C#{rows := Updated}});
                        false ->
                            erlang:cancel_timer(Timer),
                            T=erlang:start_timer(min(Idle,Deadline-Now),self(),{idle,Id}),
                            {noreply,S#{Id := C#{rows := Updated,timer := T}}}
                    end;
                false -> {noreply,S}
            end;
        _ -> {noreply,S}
    end;
handle_cast(_,S) -> {noreply,S}.
handle_info({timeout,T,{idle,Id}},S) ->
    case maps:find(Id,S) of {ok,#{timer := T}} -> finish(Id,S);_ -> {noreply,S} end;
handle_info({timeout,T,{deadline,Id}},S) ->
    case maps:find(Id,S) of {ok,#{max := T}} -> finish(Id,S);_ -> {noreply,S} end;
handle_info(_,S) -> {noreply,S}.
finish(Id,S) ->
    case maps:take(Id,S) of
        {#{from := From,rows := Rows,timer := T,max := M},Rest} ->
            erlang:cancel_timer(T),erlang:cancel_timer(M),
            gen_server:reply(From,{ok,lists:sort(maps:values(Rows))}),{noreply,Rest};
        error -> {noreply,S}
    end.

row(Id,#{<<"name">> := Name,<<"capabilities">> := Caps}) -> #{id => Id,name => Name,capabilities => Caps};
row(Id,#{<<"name">> := Name}) -> #{id => Id,name => Name}.
