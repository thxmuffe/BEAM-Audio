%% A bounded session-wide request over the signed gossip river. Each author
%% answers once; an idle timeout or the deadline ends collection, never membership.
-module(ba_quiescence).
-behaviour(gen_server).
-export([start_link/0,collect/1,collect/3,request/3,answer/3,valid_request/1,valid_answer/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
-define(IDLE_MS,2000).
-define(MAX_MS,10000).
-define(LIMIT_MS,60000).

start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).
collect(Kind) -> collect(Kind,?IDLE_MS,?MAX_MS).
collect(Kind,Idle,Max) when is_integer(Idle),Idle>0,is_integer(Max),Max>0,Max=< ?LIMIT_MS ->
    gen_server:call(ba_session_scope:ref(?MODULE),{collect,Kind,Idle,Max},Max+2000).
request(_Author,Id,#{<<"kind">> := Kind,<<"expires_ms">> := Expires}) ->
    case Kind of
        <<"devices">> ->
            _=ba_session_scope:spawn(fun() ->
                try ba_session_device_handler:capabilities(false) of
                    Caps ->
                        Name=maps:get(<<"device_name">>,Caps),
                        case erlang:system_time(millisecond)<Expires of
                            true -> ba_gossip:observe(session,<<"collect_answer:",Id/binary>>,#{<<"name">> => Name,<<"expires_ms">> => Expires});
                            false -> ok
                        end
                catch _:_ -> ok end
            end),ok
    end,
    ok.
answer(Author,Id,Value) -> gen_server:cast(ba_session_scope:ref(?MODULE),{answer,Author,Id,Value}).
valid_request(#{<<"kind">> := <<"devices">>,<<"expires_ms">> := End}=V) when map_size(V)=:=2,is_integer(End),End>0 -> ok.
valid_answer(#{<<"name">> := Name,<<"expires_ms">> := End}=V) when map_size(V)=:=2,is_integer(End),End>0,is_binary(Name),byte_size(Name)>0,byte_size(Name)=<256 ->
    true=is_list(unicode:characters_to_list(Name)),ok.

init([]) -> {ok,#{}}.
handle_call({collect,<<"devices">>,Idle,MaxMs},From,S) ->
    Id=binary:encode_hex(crypto:strong_rand_bytes(16)),
    #{device := Self}=ba_device_state:snapshot(),
    Caps=ba_session_device_handler:capabilities(false),
    Now=erlang:monotonic_time(millisecond),
    Timer=erlang:start_timer(min(Idle,MaxMs),self(),{idle,Id}),
    Max=erlang:start_timer(MaxMs,self(),{deadline,Id}),
    ba_gossip:observe(session,<<"collect_request:",Id/binary>>,#{<<"kind">> => <<"devices">>,<<"expires_ms">> => erlang:system_time(millisecond)+MaxMs}),
    {noreply,S#{Id => #{from => From,rows => #{Self => #{id => Self,name => maps:get(<<"device_name">>,Caps)}},
                         timer => Timer,max => Max,idle => Idle,deadline => Now+MaxMs}}};
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
handle_cast({answer,Author,Id,Value},S) ->
    case maps:find(Id,S) of
        {ok,#{rows := Rows,timer := Timer,idle := Idle,deadline := Deadline}=C} when not is_map_key(Author,Rows) ->
            erlang:cancel_timer(Timer),
            Wait=min(Idle,max(0,Deadline-erlang:monotonic_time(millisecond))),
            T=erlang:start_timer(Wait,self(),{idle,Id}),
            Row=#{id => Author,name => maps:get(<<"name">>,Value)},
            {noreply,S#{Id := C#{rows := Rows#{Author => Row},timer := T}}};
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
