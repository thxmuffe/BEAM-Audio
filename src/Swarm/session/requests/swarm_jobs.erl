%% Job Sessions (docs/PLAN.md, "Cheap Sessions"): a temporary Session beside the
%% one its asker is in, for work shared among a few Devices. The asker invites
%% them and renews a lease inside the job; a member leaves when the job ends or
%% the lease lapses, and forgets the Session. It is an ordinary Session with a
%% system link: shown to nobody, and dead at the expiry written in the link.
%% A member keeps the link, so it returns after a restart.
-module(swarm_jobs).
-behaviour(gen_server).
-behaviour(swarm_gossip_owners).
-export([start_link/0,start/1,stop/1,list/0,held/1,gossip_topic/1,gossip_event/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).

-define(INVITE_MS,30000).
-define(RENEW_MS,10000).
-define(LEASE_MS,30000).
%% How long the end of a job has to travel before its asker leaves.
-define(END_MS,1000).
-define(MAX_WORKERS,16).
%% A system Session's longest life, in seconds, and the clock difference allowed.
-define(MAX_LIFE_S,1800).
-define(SKEW_S,60).

start_link() -> swarm_device_scope:start_link(?MODULE).

%% In the parent Session: create a job and invite up to Workers Devices, taken
%% from those this Device is linked to or knows a way to. No list of the
%% Session is needed, and who joins is their choice.
start(Workers) when is_integer(Workers),Workers>0,Workers=<?MAX_WORKERS ->
    case swarm_session:status() of
        #{state := authorized,id := Self,grant_holders := Holders} ->
            case lists:member(Self,Holders) of
                true -> create(Self,invitees(Self,Workers));
                false -> {error,<<"Only a Device that can give rights here may start a job.">>}
            end;
        _ -> {error,<<"Join a Session first.">>}
    end;
start(_) -> {error,<<"A job has 1 to 16 workers.">>}.
stop(Job) -> gen_server:call(ref(),{stop,Job}).
held(Job) -> gen_server:call(ref(),{held,Job}).
%% This Device's jobs: its role in each, and how many of a job's Devices it is
%% linked to.
list() ->
    {ok,[#{job => Job,role => Role,
           linked => length(swarm_session_scope:run(Job,fun swarm_direct_path:connected/0))}
         || {Job,Role} <- gen_server:call(ref(),list)]}.
ref() -> swarm_device_scope:ref(?MODULE).

create(_,[]) -> {error,<<"There is no other Device to invite.">>};
create(_,Invitees) ->
    {ok,Own}=swarm_session:invite(null),
    {_,#{<<"receptions">> := Receptions}}=swarm_invitation:parse_invitation(Own),
    Seed=swarm_hex:random(16),Expires=erlang:system_time(second)+?MAX_LIFE_S,
    Nonce=swarm_invitation:system_nonce(Seed,Expires),
    #{session_id := Tab}=ask(#{<<"method">> => <<"new_session">>,<<"system">> => true}),
    case ask(#{<<"method">> => <<"create_session">>,<<"session">> => Tab,<<"name">> => <<"Job">>,<<"receptions">> => Receptions,
               <<"nonce">> => Nonce,<<"seed">> => Seed,<<"expires">> => Expires}) of
        #{<<"error">> := null,session_id := Job} ->
            #{<<"result">> := Link}=ask(#{<<"method">> => <<"invitation">>,<<"session">> => Job}),
            ok=gen_server:call(ref(),{hold,Job,#{role => asker,link => Link,expires => Expires}}),
            %% Only the Device named acts on it; others in the Session pass it on.
            [swarm_gossip:observe(Device,<<"job_invite">>,#{<<"link">> => Link}) || Device <- Invitees],
            {ok,#{job => Job,invited => Invitees}};
        _ -> ask(#{<<"method">> => <<"close_session">>,<<"session">> => Tab}),
             {error,<<"Could not create the job.">>}
    end.
invitees(Self,Workers) ->
    Known=lists:usort(swarm_direct_path:connected()++swarm_gossip_heard:indirect(?MAX_WORKERS))--[Self],
    lists:sublist([D || {_,D} <- lists:sort([{rand:uniform(),D} || D <- Known])],Workers).
ask(Command) -> swarm_sessions:request(Command).

%% ---- Records -----------------------------------------------------------------------------
gossip_topic(<<"job_invite">>) ->
    {job_invite,command,?INVITE_MS,fun(#{<<"link">> := L}=V) when map_size(V)=:=1,is_binary(L),byte_size(L)=<2048 -> ok end};
gossip_topic(<<"job_lease">>) ->
    {job_lease,promise,?LEASE_MS,fun(#{<<"beat">> := N,<<"end">> := E}=V) when map_size(V)=:=2,is_integer(N),is_boolean(E) -> ok end};
gossip_topic(_) -> undefined.

%% Both only from a Device that can give rights in the Session they arrive in:
%% the authority a Watch already asks for.
gossip_event({delivered,#{author := Author,topic := <<"job_invite">>,value := #{<<"link">> := Link}}}) ->
    case from_holder(Author) of
        true -> _=swarm_session_scope:spawn(fun() -> join(Link) end),ok;
        false -> ok
    end;
gossip_event({delivered,#{author := Author,topic := <<"job_lease">>,value := #{<<"end">> := End}}}) ->
    case from_holder(Author) of
        true -> gen_server:cast(ref(),{lease,swarm_session_scope:current(),End});
        false -> ok
    end;
gossip_event(_) -> ok.
from_holder(Author) ->
    case swarm_session:status() of
        #{id := Self,grant_holders := Holders} when Author=/=Self -> lists:member(Author,Holders);
        _ -> false
    end.
%% Only a system link that ends within the longest life is a job's.
join(Link) ->
    {_,#{<<"session">> := Job,<<"expires">> := Expires}}=swarm_invitation:parse_invitation(Link),
    true=Expires=<erlang:system_time(second)+?MAX_LIFE_S+?SKEW_S,
    %% Held before joining, so a job that never answers still lapses.
    ok=gen_server:call(ref(),{hold,Job,#{role => worker,link => Link,expires => Expires}}),
    enter(Link).
enter(Link) ->
    #{session_id := Tab}=ask(#{<<"method">> => <<"new_session">>,<<"system">> => true}),
    case ask(#{<<"method">> => <<"join_session">>,<<"session">> => Tab,<<"invitation">> => Link}) of
        #{<<"error">> := null} -> ok;
        _ -> ask(#{<<"method">> => <<"close_session">>,<<"session">> => Tab}),ok
    end.

%% ---- The jobs this Device holds ----------------------------------------------------------
%% Jobs this Device works in are kept in settings with their links, so that it
%% returns to them after a restart, and they lapse or expire if they are over.
%% A job it asked for is not resumed: the asking ended with the process.
init(Device) ->
    ok=swarm_device_scope:enter(Device,?MODULE),
    Now=erlang:system_time(second),
    Jobs=maps:from_list([{Job,arm(Job,Held#{role => worker,beat => 0})}
                         || {Job,#{expires := E}=Held} <- maps:to_list(swarm_settings:get(jobs,#{})),E>Now]),
    %% Whatever a job left behind goes first, also of one that is returned to.
    Open=[Id || #{id := Id} <- swarm_sessions:all_tabs()],
    [swarm_sessions:discard(Job) || Job <- swarm_device_store:temporary(),not lists:member(Job,Open)],
    [self() ! {return,Link} || #{link := Link} <- maps:values(Jobs)],
    {ok,save(Jobs)}.
handle_call({hold,Job,Held},_,Jobs) ->
    {reply,ok,save(Jobs#{Job => arm(Job,Held#{beat => 0})})};
handle_call({held,Job},_,Jobs) -> {reply,is_map_key(Job,Jobs),Jobs};
handle_call({stop,Job},_,Jobs) ->
    case Jobs of
        #{Job := #{role := asker,beat := Beat}} ->
            beat(Job,Beat+1,true),
            {reply,ok,Jobs#{Job := (arm(Job,maps:get(Job,Jobs),?END_MS))#{role := ending}}};
        _ -> {reply,{error,<<"No job of this Device has that ID.">>},Jobs}
    end;
handle_call(list,_,Jobs) -> {reply,[{Job,Role} || {Job,#{role := Role}} <- maps:to_list(Jobs)],Jobs}.
handle_cast({lease,Job,End},Jobs) ->
    case Jobs of
        #{Job := #{role := worker}=Held} when End -> {noreply,close(Job,Held,Jobs)};
        #{Job := #{role := worker}=Held} -> {noreply,Jobs#{Job := arm(Job,Held)}};
        _ -> {noreply,Jobs}
    end;
handle_cast(_,Jobs) -> {noreply,Jobs}.
handle_info({timeout,Ref,{job,Job}},Jobs) ->
    case Jobs of
        #{Job := #{role := asker,timer := Ref,beat := Beat,expires := E}=Held} ->
            case E>erlang:system_time(second) of
                true -> beat(Job,Beat+1,false),{noreply,Jobs#{Job := arm(Job,Held#{beat := Beat+1})}};
                false -> {noreply,close(Job,Held,Jobs)}
            end;
        #{Job := #{timer := Ref}=Held} -> {noreply,close(Job,Held,Jobs)};
        _ -> {noreply,Jobs}
    end;
handle_info({return,Link},Jobs) ->
    _=swarm_session_scope:spawn(fun() -> enter(Link) end),
    {noreply,Jobs};
handle_info(_,Jobs) -> {noreply,Jobs}.
beat(Job,N,End) ->
    swarm_session_scope:run(Job,fun() -> swarm_gossip:promise(<<"job_lease">>,#{<<"beat">> => N,<<"end">> => End}) end).
%% The asker renews; everyone else waits for the lease. Nothing outlasts the
%% expiry: a timer that reaches it finds the job over.
arm(Job,#{role := Role}=Held) ->
    arm(Job,Held,case Role of asker -> ?RENEW_MS;_ -> ?LEASE_MS end).
arm(Job,Held,Ms) ->
    case Held of #{timer := Old} -> _=erlang:cancel_timer(Old);_ -> ok end,
    Left=max(0,maps:get(expires,Held)*1000-erlang:system_time(millisecond)),
    Held#{timer => erlang:start_timer(min(Ms,Left),self(),{job,Job})}.
%% Leaving takes a moment, so it runs aside. Closing a system Session removes
%% everything it left (swarm_sessions).
close(Job,#{timer := Timer},Jobs) ->
    _=erlang:cancel_timer(Timer),
    _=swarm_session_scope:spawn(fun() -> ask(#{<<"method">> => <<"close_session">>,<<"session">> => Job}) end),
    save(maps:remove(Job,Jobs)).
save(Jobs) ->
    ok=swarm_settings:put(jobs,maps:filtermap(fun(_,#{role := worker}=Held) -> {true,maps:with([link,expires],Held)};
                                                 (_,_) -> false end,Jobs)),
    Jobs.
