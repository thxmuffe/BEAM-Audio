%% Shared diagnostic admission for all clients of this local runtime.
%% Waiters and leases belong to monitored callers. Controls never enter here.
-module(swarm_collection_limits).
-behaviour(gen_server).
-export([start_link/0,run/2,status/0,wait_ms/0,limit/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).

start_link() -> swarm_device_scope:start_link(?MODULE).
wait_ms() -> 5000.
%% How many of a Kind may run at once. A caller that reads many Devices keeps to
%% it, or everything past the short queue is refused as busy.
limit(history) -> 3;
limit(collection) -> 2.
run(Kind,Fun) ->
    Admission=try gen_server:call(swarm_device_scope:ref(?MODULE),{acquire,{swarm_session_scope:current(),Kind}},infinity)
              catch exit:_ -> {error,unavailable} end,
    case Admission of
        {ok,Ref} -> try Fun() after gen_server:cast(swarm_device_scope:ref(?MODULE),{release,Ref}) end;
        Error -> Error
    end.
status() ->
    try gen_server:call(swarm_device_scope:ref(?MODULE),status) catch exit:_ -> #{available => false} end.
init(Device) ->
    ok=swarm_device_scope:enter(Device,?MODULE),
    {ok,#{active => #{},waiting => [],rejected => 0}}.

handle_call(status,_,#{active := A,waiting := W,rejected := R}=S) ->
    {reply,#{active => map_size(A),waiting => length(W),rejected => R,
             history_limit => 3,collection_limit => 2,queue_limit => 12,wait_ms => wait_ms()},S};
handle_call({acquire,Key},From,#{active := A,waiting := W,rejected := R}=S) ->
    case available(Key,A) orelse length(W)<12 of
        false -> {reply,{error,busy},S#{rejected := R+1}};
        true ->
            Ref=monitor(process,element(1,From)),
            case available(Key,A) of
                true -> {reply,{ok,Ref},S#{active := A#{Ref => Key}}};
                false ->
                    T=erlang:send_after(wait_ms(),self(),{admission_timeout,Ref}),
                    {noreply,S#{waiting := W++[#{ref => Ref,key => Key,from => From,timer => T}]}}
            end
    end;
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
handle_cast({release,Ref},S) -> {noreply,release(Ref,S)};
handle_cast(_,S) -> {noreply,S}.
handle_info({'DOWN',Ref,process,_,_},S) -> {noreply,release(Ref,S)};
handle_info({admission_timeout,Ref},#{waiting := W,rejected := R}=S) ->
    case [E || #{ref := Id}=E <- W,Id=:=Ref] of
        [#{from := From}] ->
            gen_server:reply(From,{error,busy}),
            {noreply,(release(Ref,S))#{rejected := R+1}};
        [] -> {noreply,S}
    end;
handle_info(_,S) -> {noreply,S}.

available(Key={_,Kind},Active) ->
    length([ok || K <- maps:values(Active),K=:=Key])<limit(Kind).
release(Ref,#{active := A,waiting := W}=S) ->
    demonitor(Ref,[flush]),
    [erlang:cancel_timer(T) || #{ref := Id,timer := T} <- W,Id=:=Ref],
    pump(S#{active := maps:remove(Ref,A),waiting := [E || #{ref := Id}=E <- W,Id=/=Ref]}).
pump(#{active := A,waiting := W}=S) ->
    {Next,Pending}=lists:foldl(fun(#{key := Key,ref := Ref,from := From,timer := T}=E,{Active,Queue}) ->
        case available(Key,Active) of
            true -> erlang:cancel_timer(T),gen_server:reply(From,{ok,Ref}),{Active#{Ref => Key},Queue};
            false -> {Active,Queue++[E]}
        end
    end,{A,[]},W),
    S#{active := Next,waiting := Pending}.
