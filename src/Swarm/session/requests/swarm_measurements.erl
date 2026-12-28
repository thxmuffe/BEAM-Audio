%% Opt-in, volatile Device measurements. One on-demand owner retains results;
%% its linked sampler exists only while recording. No files or automatic start.
-module(swarm_measurements).
-behaviour(gen_server).
-export([request/2,record/2,enabled/0,start_link/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,format_status/1]).

%% The Device selects a provider once per run. A failed reading cannot
%% prevent other sources from being sampled on the same tick.
-callback names() -> [binary(),...].
-callback value(binary()) -> term().

read(Source,Name) ->
    try Source:value(Name)
    catch Class:Reason -> #{state => unavailable,error => Class,
        reason => case is_atom(Reason) of true -> Reason;false -> unavailable end} end.

request(R,Source) ->
    case swarm_requests:approve(inspect,<<"local">>) of
        ok -> action(maps:get(<<"action">>,R,<<"status">>),R,Source);
        Error -> Error
    end.
action(<<"start">>,R,Source) ->
    Available=Source:names(),
    I=maps:get(<<"interval_ms">>,R,250),Sources=maps:get(<<"sources">>,R,Available),
    case is_integer(I) andalso I>0 andalso I=<60000 andalso is_list(Sources) andalso
         Sources=/=[] andalso lists:all(fun(N) -> lists:member(N,Available) end,Sources) of
        false ->
            Names=lists:join(<<", ">>,Available),
            {error,iolist_to_binary([<<"Use interval_ms 1–60000 and sources "/utf8>>,Names,<<".">>])};
        true ->
            case ensure() of
                {ok,P} -> gen_server:call(P,{start,swarm_session_scope:current(),I,{Source,lists:usort(Sources)}});
                Error -> Error
            end
    end;
action(<<"status">>,_,_) -> call(status);
action(<<"stop">>,_,_) -> call(stop);
action(<<"read">>,R,_) ->
    After=maps:get(<<"after">>,R,0),Limit=maps:get(<<"limit">>,R,100),
    case is_integer(After) andalso After>=0 andalso is_integer(Limit) andalso Limit>0 andalso Limit=<250 of
        true -> call({read,maps:get(<<"run">>,R,latest),After,Limit});
        false -> {error,<<"Use a nonnegative after cursor and limit 1–250.">>}
    end;
action(<<"record">>,#{<<"name">> := Name,<<"value">> := Value},_) when is_binary(Name),byte_size(Name)>0 ->
    call({record,Name,Value,stamp()});
action(_,_,_) -> {error,<<"Use measurement action start, stop, status, read or record.">>}.

ensure() ->
    %% Device scope, not a Session child: results survive Session close and stop.
    case supervisor:start_child(swarm_device_scope:ref(swarm_device_sup),#{id => ?MODULE,start => {?MODULE,start_link,[]},restart => temporary}) of
        {ok,P} -> {ok,P};
        {error,{already_started,P}} -> {ok,P};
        Error -> Error
    end.
call(Request) ->
    case swarm_device_scope:where(?MODULE) of
        undefined when Request=:=status;Request=:=stop -> {ok,#{state => not_started,runs => []}};
        undefined -> {error,<<"No measurements have been started on this Device.">>};
        P -> gen_server:call(P,Request)
    end.
%% A cheap no-op while disabled. Record metadata/results, never media payloads.
enabled() -> active()/=none.
active() ->
    case swarm_device_scope:where(?MODULE) of
        undefined -> none;
        _ -> try ets:lookup(swarm_device_scope:table(?MODULE),active) of [{active,P,Run}] -> {P,Run};[] -> none catch error:badarg -> none end
    end.
record(Name,Value) when is_binary(Name) ->
    case active() of
        none -> ok;
        {P,Run} -> gen_server:cast(P,{record,Run,Name,Value,stamp()})
    end.
stamp() -> {erlang:system_time(microsecond),erlang:monotonic_time(microsecond),swarm_session_scope:current()}.

start_link() -> swarm_device_scope:start_link(?MODULE).
init(Device) ->
    ok=swarm_device_scope:enter(Device,?MODULE),
    process_flag(trap_exit,true),
    swarm_device_scope:new_table(?MODULE,[named_table,protected,ordered_set,{read_concurrency,true}]),
    {ok,#{runs => #{},active => none,latest => none}}.
handle_call({start,Scope,I,{_,Sources}=Sampled},_,#{active := none,runs := Runs}=S) ->
    case swarm_device_permission:enter(inspect) of
        {ok,Token} ->
            Run=swarm_hex:random(16),Owner=self(),Started=erlang:system_time(microsecond),
            {Pid,Ref}=swarm_session_scope:spawn_link_monitor(fun() ->
                swarm_session_scope:run(Scope,fun() ->
                    monitor(process,Owner),sample_loop(Owner,Run,I,Sampled,Token,erlang:monotonic_time(millisecond))
                end)
            end),
            Meta=#{id => Run,state => recording,session => wire_scope(Scope),interval_ms => I,sources => Sources,
                   started_at_us => Started,stopped_at_us => null,records => 0},
            ets:insert(swarm_device_scope:table(?MODULE),{active,self(),Run}),
            {reply,{ok,Meta},S#{active := #{id => Run,pid => Pid,ref => Ref},latest := Run,runs := Runs#{Run => Meta}}};
        Error -> {reply,Error,S}
    end;
handle_call({start,_,_,_},_,S) -> {reply,{error,<<"A measurement run is already recording.">>},S};
handle_call(stop,_,S) ->
    Next=stop(stopped,S),{reply,{ok,status(Next)},Next};
handle_call({revoke_permissions,_},_,S) ->
    {reply,ok,stop(consent_revoked,S)};
handle_call(status,_,S) -> {reply,{ok,status(S)},S};
handle_call({read,Requested,After,Limit},_,#{runs := Runs,latest := Last}=S) ->
    Run=case Requested of latest -> Last;_ -> Requested end,
    Reply=case maps:find(Run,Runs) of
        error -> {error,<<"Measurement run not found.">>};
        {ok,Meta} ->
            Rows=rows(ets:next(swarm_device_scope:table(?MODULE),{Run,After}),Run,Limit+1,[]),
            Page=lists:sublist(Rows,Limit),
            Next=case Page of [] -> After;_ -> maps:get(sequence,lists:last(Page)) end,
            {ok,#{run => Meta,records => Page,next => Next,eof => length(Rows)=<Limit}}
    end,
    {reply,Reply,S};
handle_call({record,Name,Value,Stamp},_,#{active := #{id := Run}}=S) ->
    {Row,Next}=append(Run,Name,Value,Stamp,S),{reply,{ok,Row},Next};
handle_call({record,_,_,_},_,S) -> {reply,{error,<<"Measurements are stopped.">>},S}.
handle_cast({record,Run,Name,Value,Stamp},#{active := #{id := Run}}=S) ->
    {_,Next}=append(Run,Name,Value,Stamp,S),{noreply,Next};
handle_cast(_,S) -> {noreply,S}.
handle_info({sample,Run,Value,Stamp},#{active := #{id := Run}}=S) ->
    {_,Next}=append(Run,<<"sample">>,Value,Stamp,S),{noreply,Next};
handle_info({'DOWN',Ref,process,_,Reason},#{active := #{ref := Ref}}=S) ->
    State=case Reason of consent_revoked -> consent_revoked;_ -> sampler_stopped end,
    {noreply,finish(State,S)};
handle_info(_,S) -> {noreply,S}.

append(Run,Name,Value,{UTC,Mono,Scope},#{runs := Runs}=S) ->
    Meta=maps:get(Run,Runs),N=maps:get(records,Meta)+1,
    Row=#{sequence => N,name => Name,value => Value,at_us => UTC,monotonic_us => Mono,session => wire_scope(Scope)},
    ets:insert(swarm_device_scope:table(?MODULE),{{Run,N},Row}),
    {Row,S#{runs := Runs#{Run := Meta#{records := N}}}}.
rows('$end_of_table',_,_,Acc) -> lists:reverse(Acc);
rows(_,_,0,Acc) -> lists:reverse(Acc);
rows({Run,_}=Key,Run,N,Acc) ->
    [{_,Row}]=ets:lookup(swarm_device_scope:table(?MODULE),Key),rows(ets:next(swarm_device_scope:table(?MODULE),Key),Run,N-1,[Row|Acc]);
rows(_,_,_,Acc) -> lists:reverse(Acc).
status(#{active := Active,runs := Runs,latest := Last}) ->
    #{state => case Active of none -> stopped;_ -> recording end,latest => wire_scope(Last),
      runs => lists:sort(fun(A,B) -> maps:get(started_at_us,A)<maps:get(started_at_us,B) end,maps:values(Runs))}.
wire_scope(undefined) -> null;
wire_scope(none) -> null;
wire_scope(Scope) -> Scope.
stop(_,#{active := none}=S) -> S;
stop(State,#{active := #{pid := P,ref := Ref}}=S) ->
    ets:delete(swarm_device_scope:table(?MODULE),active),
    exit(P,shutdown),receive {'DOWN',Ref,process,P,_} -> ok end,
    finish(State,S).
finish(State,#{active := #{id := Run},runs := Runs}=S) ->
    ets:delete(swarm_device_scope:table(?MODULE),active),
    Meta=maps:get(Run,Runs),
    S#{active := none,runs := Runs#{Run := Meta#{state := State,stopped_at_us := erlang:system_time(microsecond)}}}.
sample_loop(Owner,Run,I,{Source,Sources}=Sampled,Token,Due) ->
    receive
        {'DOWN',_,process,Owner,_} -> ok
    after max(0,Due-erlang:monotonic_time(millisecond)) ->
        case swarm_device_permission:valid(inspect,Token) of false -> exit(consent_revoked);true -> ok end,
        Stamp=stamp(),Values=#{Name => read(Source,Name) || Name <- Sources},
        Owner ! {sample,Run,Values#{scheduled_monotonic_us => Due*1000},Stamp},
        %% Anchor to the original cadence; skip missed beats rather than burst.
        Now=erlang:monotonic_time(millisecond),Next=Due+(max(0,Now-Due) div I+1)*I,
        sample_loop(Owner,Run,I,Sampled,Token,Next)
    end.
terminate(_,S) -> stop(stopped,S),ok.
format_status(Status) -> maps:map(fun(state,S) -> maps:with([active,latest],S);(log,_) -> [];(_,_) -> redacted end,Status).
