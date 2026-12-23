%% Neighbour calibration, without a leader. The Device that types /calibrate
%% only names the group: itself and its connected neighbours. Each member adds
%% one entry to the round's stack, the Session time it is ready, its output
%% count and which of them are onboard (a bit per output: next to its own
%% microphone); 0 outputs means no (calibration off, busy in another round,
%% observer). Desktop adapters play all available outputs, up to 16. An
%% iPhone plays one route at a time: on Bluetooth it plays those outputs,
%% switches to its own speaker during one silent slot, then plays that (its
%% entry's switch: the output after which the silent slot comes; 0: none).
%% Records go one hop, to neighbours only, so the rounds of other neighbour
%% groups never meet. A Device holding the complete stack derives the plan and
%% tells its neighbours; every Device repeats the plan as it arms, so members
%% that are not each other's neighbours still hear it. The plan follows from
%% the stack alone and is the same whoever sends it: sweeps start ?LEAD ms
%% after the last entry, one mono output per slot, in stack order (entry time,
%% then Device ID), at most ?SLOTS in all. Every member records the whole plan
%% on its own.
%%
%% A silent member does not hold up the round: ?WAIT ms after it began, the
%% starter plans it with those that have answered. Each later member waits
%% ?TURN ms longer, so another one does it if the starter is gone.
-module(ba_session_calibration).
-behaviour(gen_server).
-behaviour(ba_gossip_owners).
-export([gossip_topic/1,gossip_event/1]).
-export([start/1,receive_record/3,start_link/1,results/0,offsets/1,loudness/3,correction/1,reference/1,with_peers/1]).
-ifdef(TEST).
-export([unanswered/2,plan/2,wait/2]).
-endif.
-export([init/1,handle_continue/2,handle_info/2,handle_call/3,handle_cast/2,terminate/2]).
-define(STRIDE,3500).
-define(SWEEP,4000).
-define(LEAD,3000).
-define(WAIT,8000).
-define(TURN,2000).
-define(OPEN,20000).
-define(MEMBERS,8).
-define(SLOTS,128).

start(Self) ->
    Id=binary:encode_hex(crypto:strong_rand_bytes(16)),
    Members=lists:sublist([Self|lists:sort(ba_direct_path:connected()--[Self])],?MEMBERS),
    case join(Self,Id,Members) of
        ok -> publish(Id,#{<<"members">> => Members});
        Error -> Error
    end.

%% Its gossip record (ba_gossip_owners): one round's announcements, one hop,
%% short-lived; a round belongs to one neighbour group.
gossip_topic(<<"calibrate:",Id/binary>>) ->
    true=ba_hex:valid(Id,32),
    {calibration,neighbour_once,6000,fun valid_record/1};
gossip_topic(<<"spatial">>) -> {spatial,promise,infinity,fun ba_session_audio:valid/1};
gossip_topic(<<"loudness">>) -> {loudness,promise,infinity,fun ba_session_audio:valid_loudness/1};
%% The starter's volume, a request to every Device; each asks its own
%% calibration setting first. An hour, so a phone that slept still follows.
gossip_topic(<<"calibration_volume">>) -> {calibration_volume,promise,3600000,fun valid_volume/1};
gossip_topic(_) -> undefined.

gossip_event({delivered,#{author := A,topic := <<"calibrate:",Id/binary>>,value := V}}) -> receive_record(A,Id,V);
gossip_event({delivered,#{topic := <<"loudness">>,value := #{<<"round">> := Id}}}) ->
    gen_server:cast(ba_session_scope:ref(ba_session_device_handler),{calibration_loudness,Id});
gossip_event({delivered,#{author := A,topic := <<"calibration_volume">>,value := V,revision := At}}) ->
    case ba_session:published_status() of
        #{id := A} -> ok;
        _ -> gen_server:cast(ba_session_scope:ref(ba_session_device_handler),{calibration_volume,A,V,At})
    end;
%% The retained model is read from gossip by round. Replaying a saved
%% placement never starts a sweep or changes an existing alignment.
gossip_event(_) -> ok.

valid_volume(#{<<"round">> := Id,<<"volume">> := V}=R) when map_size(R)=:=2,is_integer(V),V>=1,V=<100 ->
    true=ba_hex:valid(Id,32),ok.

valid_record(#{<<"detected">> := Good,<<"total">> := Total,<<"clipped">> := Clips,<<"arrivals">> := Arrivals}=V)
        when map_size(V)=:=4,is_integer(Good),Good>=0,is_integer(Total),Total>=Good,Total=<4096,
             is_integer(Clips),Clips>=0,Clips=<4294967295,is_list(Arrivals),length(Arrivals)=:=Good ->
    %% Slots count silent switch slots too, so a slot may exceed Total.
    true=lists:all(fun([Slot,Us,SNR]) -> is_integer(Slot) andalso Slot>=1 andalso Slot=<128 andalso
                       is_integer(Us) andalso abs(Us)<1200000 andalso is_integer(SNR) andalso SNR>=0 andalso SNR=<200;
                      (_) -> false end,Arrivals),ok;
valid_record(#{<<"detected">> := Good,<<"total">> := Total,<<"clipped">> := Clips,<<"arrivals_bin">> := Bin}=V)
        when map_size(V)=:=4,is_integer(Good),Good>=0,is_integer(Total),Total>=Good,Total=<4096,
             is_integer(Clips),Clips>=0,Clips=<4294967295,is_binary(Bin),byte_size(Bin) rem 6=:=0,
             byte_size(Bin) div 6=<Good,byte_size(Bin)=<768 ->
    true=lists:all(fun({Slot,Us,SNR}) -> Slot>=1 andalso Slot=<128 andalso abs(Us)<1200000 andalso SNR=<200 end,
                  [{Slot,Us,SNR} || <<Slot:8,Us:32/signed,SNR:8>> <= Bin]),ok;
valid_record(#{<<"failed">> := Text}=V) when map_size(V)=:=1,is_binary(Text),byte_size(Text)=<640 -> ok;
valid_record(#{<<"members">> := Members}=V) when map_size(V)=:=1,is_list(Members),Members=/=[],length(Members)=<8 ->
    true=lists:all(fun(Id) -> ba_hex:valid(Id,64) end,Members),ok;
%% Bluetooth: a bit per output; absent from Devices before 2026-12-21.
valid_record(#{<<"ready_ms">> := T,<<"outputs">> := N,<<"onboard">> := M,<<"switch">> := W,<<"reach_mm">> := R}=V)
        when map_size(V)=:=5 orelse map_size(V)=:=6,is_integer(T),T>0,is_integer(N),N>=0,N=<16,is_integer(M),M>=0,M<(1 bsl N),
             is_integer(W),W>=0,(W=:=0 orelse W<N),is_integer(R),R>=10,R=<1000 ->
    true=case maps:find(<<"bluetooth">>,V) of
        error -> map_size(V)=:=5;
        {ok,B} -> is_integer(B) andalso B>=0 andalso B<(1 bsl N)
    end,ok;
valid_record(#{<<"start_ms">> := Start,<<"stack">> := Stack}=V)
        when map_size(V)=:=2,is_integer(Start),Start>0,is_list(Stack),Stack=/=[],length(Stack)=<8 ->
    true=lists:all(fun([Id,N,M,W,R|B]) -> ba_hex:valid(Id,64) andalso is_integer(N) andalso N>=1 andalso N=<16
                                         andalso is_integer(M) andalso M>=0 andalso M<(1 bsl N)
                                         andalso is_integer(W) andalso W>=0 andalso (W=:=0 orelse W<N)
                                         andalso is_integer(R) andalso R>=10 andalso R=<1000
                                         andalso case B of [] -> true; [X] -> is_integer(X) andalso X>=0 andalso X<(1 bsl N); _ -> false end;
                      (_) -> false end,Stack),
    %% A switching Device's silent slot counts too.
    true=lists:sum([N+min(W,1) || [_,N,_,W|_] <- Stack])=<128,ok.

receive_record(Author,Id,#{<<"detected">> := Good,<<"total">> := Total,<<"clipped">> := Clips}=V) ->
    %% A member's arrivals, for the two-way fit: what its microphone heard.
    Arrivals=case maps:find(<<"arrivals_bin">>,V) of
        {ok,Bin} -> {ok,[[Slot,Us,SNR] || <<Slot:8,Us:32/signed,SNR:8>> <= Bin]};
        error -> maps:find(<<"arrivals">>,V)
    end,
    [gen_server:cast(ba_session_scope:ref(ba_session_device_handler),{calibration_peer,Id,Author,A}) || {ok,A} <- [Arrivals]],
    report(Author,Good,Total,Clips);
receive_record(Author,Id,#{<<"failed">> := Text}) ->
    gen_server:cast(ba_session_scope:ref(ba_session_device_handler),{calibration_peer,Id,Author,failed}),
    %% A member that fails before the round starts counts itself out.
    [Pid ! {round,Id,Author,failed} || Pid <- [ba_session_scope:whereis(ba_local_calibration)],is_pid(Pid)],
    problem(Author,["Calibration failed. ",Text]);
receive_record(Author,Id,#{<<"members">> := Members}) ->
    case ba_session:published_status() of
        #{state := authorized,id := Self} when Author=/=Self ->
            case lists:member(Self,Members) andalso join(Self,Id,Members) of
                {error,Reason} ->
                    entry(Id,0,0,0,150,0),
                    [begin over(Id),notice(Self,["is not taking part in a neighbour's calibration. ",Reason]) end || is_binary(Reason)],
                    ok;
                _ -> ok
            end;
        _ -> ok
    end;
receive_record(Author,Id,Value) ->
    case ba_session_scope:whereis(ba_local_calibration) of
        undefined -> ok;
        Pid -> Pid ! {round,Id,Author,Value}
    end.

join(Self,Id,Members) ->
    case {application:get_env(ba_device,session_observer,false),ba_session_scope:whereis(ba_local_calibration)} of
        {true,_} -> {error,observer};
        {_,P} when is_pid(P) -> {error,<<"Calibration is already running.">>};
        _ ->
            case ba_device_config:calibration_role() of
                skip -> {error,<<"Calibration is disabled.">>};
                Role -> approve(Self,Id,Members,Role)
            end
    end.

permissions(speaker) -> [calibrate_speaker];
permissions(measure) -> [calibrate_speaker,calibrate_microphone].

approve(Self,Id,[Starter|_]=Members,Role) ->
    From=case Starter of Self -> <<"local">>;_ -> Starter end,
    case [R || K <- permissions(Role),{error,R} <- [ba_requests:approve(K,From)]] of
        [] ->
            case ba_audio_sup:start_analysis(Id,?MODULE,[#{id => Id,self => Self,members => Members,role => Role,stack => #{}}]) of
                {ok,_} -> ok;
                _ -> {error,<<"Cannot start calibration.">>}
            end;
        _ -> {error,<<"Check calibration permissions in Notifications and Settings, then retry /calibrate.">>}
    end.

%% Share the local calibration registration with the standalone CLI.
start_link(S) -> gen_server:start_link(ba_session_scope:registration(ba_local_calibration),?MODULE,S,[]).
init(S) ->
    process_flag(trap_exit,true),
    {ok,S,{continue,open}}.

handle_continue(open,#{self := Self,members := Members,role := Role}=S) ->
    maybe
        Role ?= ba_device_config:calibration_role(),
        true ?= lists:all(fun(K) -> element(1,ba_device_permission:enter(K))=:=ok end,permissions(Role)),
        {ok,E} ?= ba_audio_engine:ensure(),
        monitor(process,E),
        notice(Self,<<"is preparing for Session calibration.">>),
        Op=case Role of speaker -> speaker_open; measure -> local_open end,
        Ref=ba_audio_engine:send_command(E,#{op => Op,all_outputs => true}),
        erlang:send_after(wait(Self,Members),self(),timeout),
        erlang:send_after(?OPEN,self(),open_timeout),
        {noreply,S#{engine => E,opening => Ref}}
    else
        _ -> fail(S,<<"Cannot acquire the microphone and speakers.">>)
    end.

handle_info(timeout,#{path := _}=S) -> {noreply,S};
%% Not ready itself yet: another member plans the round, or this one in a moment.
handle_info(timeout,#{opening := _}=S) -> erlang:send_after(?TURN,self(),timeout),{noreply,S};
handle_info(timeout,#{stack := Stack}=S) ->
    {ok,Now}=ba_clock:session_time(erlang:monotonic_time(nanosecond)),
    arm(plan(Now div 1000000,Stack),S);
handle_info(open_timeout,#{opening := _}=S) -> fail(S,<<"The microphone and speakers did not open in time.">>);
handle_info(open_timeout,S) -> {noreply,S};
handle_info({round,Id,_,#{<<"start_ms">> := _}},#{id := Id,opening := _}=S) ->
    fail(S,<<"The round started before the microphone and speakers here were open.">>);
handle_info({'DOWN',_,process,_,_},S) -> fail(maps:remove(engine,S),<<"Audio engine stopped.">>);
handle_info({round,Id,_,#{<<"start_ms">> := _}=Plan},#{id := Id,format := _}=S) when not is_map_key(path,S) ->
    arm(Plan,S);
handle_info({round,Id,A,failed},#{id := Id,members := Members,stack := Stack}=S)
        when not is_map_key(path,S),not is_map_key(A,Stack) ->
    case lists:member(A,Members) of
        true -> add(A,#{<<"ready_ms">> => 0,<<"outputs">> => 0,<<"onboard">> => 0,<<"switch">> => 0,<<"reach_mm">> => 150},S);
        false -> {noreply,S}
    end;
handle_info({round,Id,A,#{<<"ready_ms">> := _}=Entry},#{id := Id,members := Members}=S) when not is_map_key(path,S) ->
    case lists:member(A,Members) of
        true -> add(A,Entry,S);
        false -> {noreply,S}
    end;
handle_info(Msg,#{opening := Ref}=S) ->
    case gen_server:check_response(Msg,Ref) of
        {reply,{ok,#{output_channels := 0}}} ->
            #{id := Id,self := Self}=S,
            entry(Id,0,0,0,150,0),
            over(Id),
            notice(Self,<<"skipped calibration because a microphone or speaker is missing.">>),
            {stop,normal,maps:remove(engine,S)};
        {reply,{ok,#{output_channels := N}=Format}} ->
            [problem(maps:get(self,S),[<<"Calibration skipped ">>,maps:get(name,Issue),<<": ">>,maps:get(error,Issue)])
             || Issue <- maps:get(skipped_devices,Format,[])],
            ready(N,(maps:remove(opening,S))#{format => Format});
        {reply,{error,Reason}} -> fail(maps:remove(engine,S),Reason);
        {error,_} -> fail(maps:remove(engine,S),<<"Audio engine stopped.">>);
        no_reply -> {noreply,S}
    end;
handle_info(stop,#{engine := E}=S) ->
    Result=ba_audio_engine:command(E,#{op => local_stop}),
    Closed=maps:remove(engine,S),
    case Result of
        {ok,_} when map_get(role,S)=:=speaker ->
            %% No local measurements to replace the last valid profile.
            #{id := Id,self := Self}=S,
            publish(Id,#{<<"detected">> => 0,<<"total">> => 0,<<"clipped">> => 0,<<"arrivals">> => []}),
            over(Id),
            report(Self,0,0,0),
            {stop,normal,Closed};
        {ok,Recording} ->
            erlang:send_after(max(30000,length(maps:get(slots,S))*2000),self(),analysis_timeout),
            self() ! analyse,
            {noreply,Closed#{analyser => E,recording => Recording}};
        {error,Reason} -> fail(Closed,Reason)
    end;
handle_info(switch,#{engine := E}=S) ->
    case ba_audio_engine:command(E,#{op => local_switch}) of
        {ok,_} -> {noreply,S};
        {error,Reason} -> fail(S,Reason)
    end;
handle_info(analysis_timeout,S) -> fail(S,<<"Analysis timed out.">>);
handle_info(analyse,#{analyser := E}=S) ->
    case ba_audio_engine:command(E,#{op => local_result}) of
        {ok,#{pending := true}} -> erlang:send_after(150,self(),analyse),{noreply,S};
        {ok,#{pairs := Pairs}=Analysis} -> complete(Pairs,S#{input_errors => maps:get(input_errors,Analysis,[])});
        {error,Reason} -> fail(S,Reason)
    end;
handle_info(_,S) -> {noreply,S}.

ready(N,#{id := Id,self := Self,format := Format,members := [Starter|_]}=S) ->
    %% Sweeps start at least 3 s from now. A silent starter asks for nothing.
    [ba_gossip:promise(<<"calibration_volume">>,#{<<"round">> => Id,<<"volume">> => V})
     || Self=:=Starter,V <- lists:sublist(volumes(Format),1),is_integer(V),V>0],
    Entry=entry(Id,N,maps:get(onboard,Format,(1 bsl N)-1),maps:get(switch_after,Format,0),maps:get(reach_mm,Format,150),
                maps:get(bluetooth,Format,0)),
    add(Self,Entry,S).

%% The stack is complete once every member has answered.
add(A,Entry,#{members := Members,stack := Stack}=S) ->
    Next=Stack#{A => Entry},
    case lists:all(fun(M) -> maps:is_key(M,Next) end,Members) of
        true -> arm(plan(0,Next),S#{stack := Next});
        false -> {noreply,S#{stack := Next}}
    end.

%% How long this Device waits for the others, by its place among the members.
wait(Self,Members) -> ?WAIT+?TURN*length(lists:takewhile(fun(M) -> M=/=Self end,Members)).

%% The engine's Session time must agree with this Device's own; after the host
%% clock stopped (the Mac slept) it lags. Re-align it now and say so.
audio_clock(_,Off) when abs(Off)=<250000000 -> ok;
audio_clock(E,Off) ->
    gen_server:cast(E,{clock_synced,1000}),
    {error,iolist_to_binary(io_lib:format(
        "This Device's audio clock is ~.1f s ~s its Session clock, as after the computer slept. "
        "It is re-aligning now; start the round again.",[abs(Off)/1.0e9,case Off<0 of true -> "behind";false -> "ahead of" end]))}.
%% The member whose ready time is furthest ahead of this Device's clock set the start.
ahead(Stack,MineMs) ->
    case lists:sort([{T,D} || D := #{<<"ready_ms">> := T} <- Stack]) of
        [] -> [];
        Sorted ->
            {T,D}=lists:last(Sorted),
            case T-MineMs of
                Ms when Ms>1000 -> io_lib:format(" Device ~s's clock reads ~.1f s ahead of this Device's.",[binary:part(D,0,min(12,byte_size(D))),Ms/1000]);
                _ -> []
            end
    end.

%% Devices past ?SLOTS outputs play only their first ones, or none. Each
%% stack item: [Device, outputs, onboard, switch, reach, Bluetooth], the
%% masks a bit per output. Sweeps start ?LEAD ms after the last entry, or after
%% Now when the round did not wait for everyone.
plan(Now,Stack) ->
    Entries=lists:sort([{T,D,N,M,W,R,maps:get(<<"bluetooth">>,E,0)}
                        || {D,#{<<"ready_ms">> := T,<<"outputs">> := N,<<"onboard">> := M,<<"switch">> := W,
                                <<"reach_mm">> := R}=E} <- maps:to_list(Stack)]),
    {Planned,_}=lists:mapfoldl(fun({_,D,N,M,W,R,B},Left) -> {[K|_]=E,Used}=take(N,M,W,Left),
                                   {[D|E]++[R,B band ((1 bsl K)-1)],Left-Used} end,?SLOTS,Entries),
    #{<<"start_ms">> => lists:max([Now|[T || {T,_,_,_,_,_,_} <- Entries]])+?LEAD,
      <<"stack">> => [E || [_,K|_]=E <- Planned,K>0]}.

%% [outputs, onboard, switch] that fit in Left slots, and the slots they use.
%% A switching Device keeps its second outputs only with room for the silent slot.
take(N,M,W,Left) when W>0,N>W,Left>=W+2 -> K=min(N,Left-1),{[K,M band ((1 bsl K)-1),W],K+1};
take(N,M,W,Left) -> K=lists:min([N,Left|[W || W>0]]),{[K,M band ((1 bsl K)-1),0],K}.

%% Every slot of the plan: {Device, output}, output 0 for a silent slot.
slots(Stack) ->
    lists:append([[{D,C} || C <- lists:seq(1,W)]++[{D,0} || W>0]++[{D,C} || C <- lists:seq(W+1,K)] || [D,K,_,W|_] <- Stack]).

%% Reach: how far the Device's own speakers are from its microphone, at most (mm).
entry(Id,N,Onboard,Switch,Reach,Bluetooth) ->
    {ok,Now}=ba_clock:session_time(erlang:monotonic_time(nanosecond)),
    Entry=#{<<"ready_ms">> => Now div 1000000,<<"outputs">> => N,<<"onboard">> => Onboard,<<"switch">> => Switch,
            <<"reach_mm">> => Reach,<<"bluetooth">> => Bluetooth band ((1 bsl N)-1)},
    publish(Id,Entry),
    Entry.

publish(Id,Value) -> ba_gossip:promise(<<"calibrate:",Id/binary>>,Value).

arm(#{<<"start_ms">> := Start,<<"stack">> := Stack}=Plan,
    #{id := Id,self := Self,engine := E,format := #{output_channels := N},members := [Starter|_]=Members,stack := Answers}=S) ->
    publish(Id,Plan),
    %% Only the starter is sure to be everyone's neighbour, so only it can tell who was silent.
    [problem(Self,["Calibration goes on without everyone: ",unanswered(Members,Answers)])
     || Self=:=Starter,lists:any(fun(M) -> not is_map_key(M,Answers) end,Members)],
    Slots=slots(Stack),
    Onboard=#{Device => M || [Device,_,M|_] <- Stack},
    Reach=#{Device => R || [Device,_,_,_,R|_] <- Stack},
    Bluetooth=#{Device => case Rest of [B] -> B; [] -> 0 end || [Device,_,_,_,_|Rest] <- Stack},
    maybe
        [{K,W}] ?= [{C,X} || [D,C,_,X|_] <- Stack,D=:=Self],
        ok ?= check(K=<N,io_lib:format("The plan has ~B outputs for this Device, but its audio device now has ~B.",[K,N])),
        {ok,#{internal_ns := Host,session_ns := Now}} ?= ba_audio_engine:command(E,#{op => clock}),
        ok ?= check(is_integer(Now),"The audio clock has no Session time yet."),
        {ok,Mine} ?= ba_clock:session_time(erlang:monotonic_time(nanosecond)),
        ok ?= audio_clock(E,Now-Mine),
        Remaining=Start-Now div 1000000,
        ok ?= check(Remaining>300 andalso Remaining=<5000,
                    [io_lib:format("The round starts in ~B ms by this Device's clock; it must be 300 to 5000 ms away.",[Remaining]),
                     ahead(maps:get(stack,S,#{}),Mine div 1000000)]),
        First=Host+Start*1000000-Now,
        Offset=length(lists:takewhile(fun({D,_}) -> D=/=Self end,Slots)),
        Dir=filename:join(filename:basedir(user_cache,"beam-audio"),"round-"++binary_to_list(maps:get(id,S))++"-"++binary_to_list(Self)),
        ok ?= filelib:ensure_dir(Dir),
        ok ?= file:make_dir(Dir),
        ok ?= file:change_mode(Dir,8#700),
        Path=filename:join(Dir,"mic.wav"),
        Play=#{op => local_play,path => unicode:characters_to_binary(Path),ms => ?SWEEP,
               first_host_ns => First,count => length(Slots),start_host_ns => First+Offset*?STRIDE*1000000,stride_ms => ?STRIDE,
               channels => K,switch_after => W},
        case ba_audio_engine:command(E,Play) of
            {ok,_} ->
                %% The last slot's analysis window ends 1.2 s after its sweep.
                Duration=Remaining+(length(Slots)-1)*?STRIDE+?SWEEP+1500,
                erlang:send_after(Duration,self(),stop),
                %% Its own speaker 1.5 s into the silent slot: 1 s after the
                %% last Bluetooth sweep, which may play late, and 2 s before the next.
                [erlang:send_after(Remaining+(Offset+W)*?STRIDE+1500,self(),switch) || W>0],
                case maps:get(role,S) of
                    speaker -> notice(Self,<<"is playing calibration sweeps without recording.">>);
                    measure -> notice(Self,io_lib:format("is recording ~B Devices, ~B mono outputs.",[length(Stack),length([C || {_,C} <- Slots,C>0])]))
                end,
                {noreply,S#{path => Path,slots => Slots,onboard => Onboard,bluetooth => Bluetooth,reach => Reach,start => Start}};
            {error,Why} -> fail(S#{path => Path},Why)
        end
    else
        [] -> fail(S,<<"The round started without this Device, which answered too late.">>);
        {ok,_} -> fail(S,<<"The audio clock gave no reading.">>);
        {error,Reason} when is_atom(Reason) -> fail(S,list_to_binary(file:format_error(Reason)));
        {error,Reason} -> fail(S,Reason);
        _ -> fail(S,<<"Output count changed.">>)
    end.

handle_call({revoke_permissions,_},_,S) -> {stop,normal,ok,S};
handle_call(_,_,S) -> {reply,{error,unknown_call},S}.
handle_cast(_,S) -> {noreply,S}.

terminate(_,S) ->
    case maps:find(engine,S) of
        {ok,E} -> try ba_audio_engine:command(E,#{op => local_stop},3000) catch exit:_ -> ok end;
        error -> ok
    end,
    case maps:find(path,S) of
        {ok,Path} -> file:del_dir_r(filename:dirname(Path));
        error -> ok
    end.

%% Neighbours see the reason too, as they see results.
fail(#{id := Id,self := Self}=S,Reason) ->
    Text=case is_binary(Reason) of true -> Reason;false -> <<"Audio unavailable.">> end,
    problem(Self,["Calibration failed. ",Text]),
    over(Id),
    publish(Id,#{<<"failed">> => unicode:characters_to_binary(string:slice(Text,0,160))}),
    {stop,normal,S}.
notice(Self,Text) -> ba_chat:notice(calibration,Self,iolist_to_binary(Text),info).
problem(Self,Text) -> ba_chat:notice(calibration,Self,iolist_to_binary(Text),error).
%% This Device already said why it has no result from this round.
over(Id) -> gen_server:cast(ba_session_scope:ref(ba_session_device_handler),{calibration_over,Id}).

complete(Pairs,#{self := Self,slots := Slots,onboard := Onboard,format := Format,recording := Recording,id := Id,start := Start}=S) ->
    %% A silent slot (output 0) has no result.
    Results=[P#{output_device => Device,output_channel => Ch,onboard => maps:get(Device,Onboard) band (1 bsl (Ch-1)) =/= 0,
                bluetooth => maps:get(Device,maps:get(bluetooth,S,#{}),0) band (1 bsl (Ch-1)) =/= 0,
                detected => SNR>=20 andalso abs(Delay)<1200}
             || #{slot := Index,arrival_ms := Delay,ir_snr_db := SNR}=P <- Pairs,{Device,Ch} <- [lists:nth(Index,Slots)],Ch>0],
    Snapshot=Format#{round => Id,device => Self,start_ms => Start,stride_ms => ?STRIDE,
                     recording => Recording,pairs => Results,volumes => volumes(Recording),reach_mm => maps:get(reach,S,#{}),
                     input_errors => maps:get(input_errors,Recording,[])++maps:get(input_errors,S,[])},
    %% The Session's Device handler saves only this Device's measurements.
    gen_server:cast(ba_session_scope:ref(ba_session_device_handler),{calibration_result,Snapshot}),
    Good=length([ok || #{detected := true} <- Results]),
    Clips=maps:get(clipped,Recording),
    %% Neighbour positions use this Device's reference microphone, not an
    %% arbitrarily placed USB/Bluetooth microphone. Keep all input pairs locally.
    %% One representative per output also bounds the network record to one datagram.
    Arrivals=reference(Results),
    Summary=#{<<"detected">> => Good,<<"total">> => length(Results),<<"clipped">> => Clips},
    Value=case length(Results)=<32 andalso length(Arrivals)=:=Good of
        true -> Summary#{<<"arrivals">> => Arrivals};
        false -> Summary#{<<"arrivals_bin">> => << <<Slot:8,Us:32/signed,SNR:8>> || [Slot,Us,SNR] <- Arrivals >>}
    end,
    publish(Id,Value),
    report(Self,Good,length(Results),Clips),
    {stop,normal,S}.

%% Who did not answer, by the 12-character ID Monitor shows: a Device
%% on an older build sends records the others reject, which looks like silence.
unanswered(Members,Stack) ->
    Silent=[binary:part(D,0,12) || D <- Members,not is_map_key(D,Stack)],
    iolist_to_binary([io_lib:format("~B of ~B Devices answered in time",[map_size(Stack),length(Members)]),
                      case Silent of [] -> "."; _ -> ["; no answer from ",lists:join(", ",Silent),"."] end]).

check(true,_) -> ok;
check(false,Why) -> {error,iolist_to_binary(Why)}.

report(Device,0,0,0) -> notice(Device,<<"finished speaker-only calibration.">>);
report(Device,Good,Total,Clips) ->
    notice(Device,io_lib:format("finished Session calibration. ~B/~B paths detected, ~B clipped samples.",
                                [Good,Total,Clips])).

reference(Results) ->
    ReferencePairs=[P || #{detected := true}=P <- Results,maps:get(reference_input,P,true)],
    Reference=lists:foldl(fun(#{slot := Slot,ir_snr_db := SNR}=P,Acc) ->
        case maps:find(Slot,Acc) of
            {ok,#{ir_snr_db := Better}} when Better>=SNR -> Acc;
            _ -> Acc#{Slot => P}
        end
    end,#{},ReferencePairs),
    [[Slot,max(-1199999,min(1199999,round(Delay*1000))),max(0,min(200,round(SNR)))]
              || {Slot,#{arrival_ms := Delay,ir_snr_db := SNR}} <- lists:sort(maps:to_list(Reference))].

%% This Device's latest results, for its own views (AVOIN's Space view):
%% the CLI's saved local measurement and the last saved Session round, or null.
%% The round lists under peers what each other member's microphone heard, as
%% far as their matching records have reached this Device. The map is null, or
%% the earlier round that still places the Devices (ba_session_audio:remap/2).
results() ->
    {Session,Map}=try gen_server:call(ba_session_scope:ref(ba_session_device_handler),calibration_result,2000)
                  catch exit:_ -> {null,null} end,
    Round=with_peers(Session),
    #{local => read_local(),session => Round,map => with_peers(Map),
      offsets => case Round of null -> #{}; _ -> offsets(Round) end,
      applied => ba_session_audio:settings()}.

%% Output timing from a round. Each arrival is t = out + d/c + in: when the
%% output really played after its scheduled Session time, the sound's travel
%% and the microphone's own delay. Only onboard outputs (next to their own
%% Device's microphone) are taken to be at their Device. Two Devices that both
%% play onboard and record give their distance with every latency cancelled,
%% d/c = (t_AB + t_BA - t_AA - t_BB)/2. Onboard outputs and the distances give
%% each onboard output's lateness and each microphone's delay, by medians so
%% one wrong reading does not move the others. The distances also place the
%% microphones (classical scaling). A separate speaker (Bluetooth, a wired
%% speaker) is assumed only to be within ?SPEAKER_M of them: its position and
%% lateness are fitted together from what every microphone heard, which needs
%% at least 4 microphones apart from each other. With fewer, its lateness is
%% only known to lie in a range. Devices on one computer that play through the
%% same separate speaker get one value (one_speaker/5).
%%
%% Returns, per Device, the lateness in ms of its playback output (channel 1,
%% the route normal audio uses) relative to the median Device that was solved
%% (or its measured onboard reference when every playback output is a range):
%% a number, what that Device's output_correction should be, or #{min, max,
%% estimate} when unresolved: the estimate takes the speaker to be ?LIKELY_M from
%% the nearest microphone, as in a room, and is applied instead; it is off by
%% 2.9 ms per metre that is wrong. A Device absent from the map was not heard well enough.
-define(SPEAKER_M,15.0).
-define(LIKELY_M,2.5).
-define(MS_PER_M,(1000/343.0)).
-define(NEAR_MS,(0.5*?MS_PER_M)).
offsets(#{pairs := _,peers := _}=Round) ->
    {Obs,Slots,Ref,Dist}=distances(Round),
    Devices=lists:usort([D || {D,_,_} <- maps:values(Slots)]),
    Travel=fun(D,M) when D=:=M -> {ok,0.0}; (D,M) -> maps:find({D,M},Dist) end,
    Onboard=[{S,M,A-X} || {S,M,A} <- Obs,{D,_,true} <- [maps:get(S,Slots)],{ok,X} <- [Travel(D,M)]],
    {Out,In}=solve(Onboard,20),
    Pos=place(lists:usort([M || {_,M,_} <- Obs]),Dist),
    Late=fun(S) ->
        case maps:get(S,Slots) of
            {_,_,true} -> maps:find(S,Out);
            {_,_,false} -> speaker([{P,A-I} || {S1,M,A} <- Obs,S1=:=S,{ok,P} <- [maps:find(M,Pos)],{ok,I} <- [maps:find(M,In)]])
        end
    end,
    Alone=[{D,S,L} || D <- Devices,S := {D1,1,_} <- Slots,D1=:=D,L <- [Late(S)],L=/=error],
    Playback=[{D,together([L || {E,S1,L} <- Alone,E=:=D orelse one_speaker({D,S},{E,S1},Obs,Slots,Dist)])} || {D,S,_} <- Alone],
    Reference=case [L || {_,{ok,L}} <- Playback] of
        %% External defaults may all be ranges (e.g. native and Web sharing
        %% Bluetooth). Secondary onboard outputs still anchor the same round;
        %% do not discard its corrections or keep a stale saved correction.
        [] -> [L || S <- maps:values(Ref),{ok,L} <- [maps:find(S,Out)]];
        Solved -> Solved
    end,
    case Reference of
        [] -> #{};
        _ ->
            Mid=median(Reference),
            maps:from_list([{D,case L of {ok,V} -> round1(V-Mid); {range,Lo,Hi} -> #{min => round1(Lo-Mid),max => round1(Hi-Mid),estimate => round1(max(Lo,Hi-?LIKELY_M*?MS_PER_M)-Mid)} end}
                            || {D,L} <- Playback])
    end;
offsets(_) -> #{}.

%% Whether two Devices' outputs are one separate speaker: the Devices are on
%% one computer, and every microphone, one elsewhere included, hears the two
%% outputs the same time apart, so they come from one place. A Bluetooth
%% speaker's delay can change between their sweeps (31 ms seen), but both play
%% through it at once, so different corrections would sound as an echo.
one_speaker({D,S},{E,T},Obs,Slots,Dist) ->
    case {maps:get(S,Slots),maps:get(T,Slots),maps:get({D,E},Dist,infinity)<?NEAR_MS} of
        {{_,_,false},{_,_,false},true} ->
            Apart=[{M,A-B} || {S1,M,A} <- Obs,S1=:=S,{T1,M1,B} <- Obs,T1=:=T,M1=:=M],
            Mid=case Apart of [] -> 0; _ -> median([X || {_,X} <- Apart]) end,
            Agree=[M || {M,X} <- Apart,abs(X-Mid)=<1.5],
            length(Agree)>=2 andalso 2*length(Agree)>length(Apart)
                andalso lists:any(fun(M) -> maps:get({D,M},Dist,0)>=?NEAR_MS end,Agree);
        _ -> false
    end.
%% One lateness from the readings of one speaker: placed ones before ranges.
together(Ls) ->
    Mean=fun(Vs) -> lists:sum(Vs)/length(Vs) end,
    case [V || {ok,V} <- Ls] of
        [] -> {range,Mean([Lo || {range,Lo,_} <- Ls]),Mean([Hi || {range,_,Hi} <- Ls])};
        Placed -> {ok,Mean(Placed)}
    end.

%% What every microphone heard, the outputs by slot, each Device's first
%% onboard output, and the two-way distances (ms of travel).
distances(#{pairs := Own,peers := Peers}=Round) ->
    Self=maps:get(device,Round),
    Obs=[{S,Self,A} || #{slot := S,arrival_ms := A}=P <- Own,maps:get(detected,P,false)]++
        [{S,M,A} || #{device := M,pairs := Heard} <- Peers,#{slot := S,arrival_ms := A} <- Heard],
    Slots=#{S => {D,Ch,maps:get(onboard,P,true)} || #{slot := S,output_device := D,output_channel := Ch}=P <- Own},
    T=#{{S,M} => A || {S,M,A} <- Obs},
    Devices=lists:usort([D || {D,_,_} <- maps:values(Slots)]),
    Ref=maps:from_list([{D,S} || D <- Devices,
                                 [{_,S}|_] <- [lists:sort([{Ch,S} || S := {D1,Ch,true} <- Slots,D1=:=D])]]),
    Dist=maps:from_list(lists:append(
        [case [maps:find(K,T) || K <- [{RA,B},{RB,A},{RA,A},{RB,B}]] of
             [{ok,AB},{ok,BA},{ok,AA},{ok,BB}] -> X=max(0.0,(AB+BA-AA-BB)/2),[{{A,B},X},{{B,A},X}];
             _ -> []
         end || A := RA <- Ref,B := RB <- Ref,A<B])),
    {Obs,Slots,Ref,Dist}.

%% How loud each output is, in dB against the middle Device. A level is
%% output loudness + microphone sensitivity, so what several microphones heard
%% separates the two. Measured only: nothing plays louder or quieter for it.
%% A microphone next to an onboard output (its own Device's, or one that
%% shares the computer) is left out: closeness, not loudness, would decide.
%% Other distances are not corrected. Outputs that no chain of microphones
%% connects to the rest are absent; [] without at least two Devices.
%% Levels: [{Slot, Microphone, dB}]. Volumes: Device => percent per output.
loudness(Round,Levels,Volumes) ->
    {_,Slots,_,Dist}=distances(Round),
    Far=fun(_,{_,_,false}) -> true; (M,{M,_,true}) -> false; (M,{D,_,true}) -> maps:get({D,M},Dist,?NEAR_MS)>=?NEAR_MS end,
    Rows=connected([R || {S,M,_}=R <- Levels,{ok,Output} <- [maps:find(S,Slots)],Far(M,Output)]),
    Out=average(Rows,200,#{}),
    Main=[Db || S := Db <- Out,{_,1,_} <- [maps:get(S,Slots)]],
    case length(lists:usort([D || S := _ <- Out,{D,_,_} <- [maps:get(S,Slots)]]))>=2 andalso Main=/=[] of
        false -> [];
        true ->
            Mid=median(Main),
            [#{output_device => D,output_channel => Ch,db => round1(Db-Mid),
               volume => case lists:nthtail(min(Ch-1,length(V)),V) of [Percent|_] -> Percent; [] -> null end,
               microphones => length([ok || {S1,_,_} <- Rows,S1=:=S])}
             || {S,Db} <- lists:sort(maps:to_list(Out)),{D,Ch,_} <- [maps:get(S,Slots)],V <- [maps:get(D,Volumes,[])]]
    end.

%% The same fit as solve/2 with averages: on few readings medians can stop
%% short of the answer, and a level has no reflection's outlier to resist.
average(Rows,N,In) ->
    Mean=fun(KVs) -> maps:map(fun(_,Vs) -> lists:sum(Vs)/length(Vs) end,
                              maps:groups_from_list(fun({K,_}) -> K end,fun({_,V}) -> V end,KVs)) end,
    Out=Mean([{S,Db-maps:get(M,In,0.0)} || {S,M,Db} <- Rows]),
    case N of
        0 -> Out;
        _ -> average(Rows,N-1,Mean([{M,Db-maps:get(S,Out)} || {S,M,Db} <- Rows]))
    end.

%% The largest set of readings joined by common outputs and microphones.
connected([]) -> [];
connected([{S,M,_}|_]=Rows) ->
    {In,Rest}=joined([S],[M],Rows),
    Other=connected(Rest),
    case length(Other)>length(In) of true -> Other; false -> In end.
joined(Ss,Ms,Rows) ->
    {In,Rest}=lists:partition(fun({S,M,_}) -> lists:member(S,Ss) orelse lists:member(M,Ms) end,Rows),
    case {lists:usort([S || {S,_,_} <- In]),lists:usort([M || {_,M,_} <- In])} of
        {Ss,Ms} -> {In,Rest};
        {MoreS,MoreM} -> joined(MoreS,MoreM,Rows)
    end.

%% The system volume of each output channel, in percent; null when unknown.
volumes(Format) ->
    lists:append([lists:duplicate(N,case V>=0 of true -> round(V*100); false -> null end)
                  || #{channels := N,volume := V} <- maps:get(outputs,Format,[])]).

%% r = out(slot) + in(microphone), alternating medians from in = 0.
solve(R,0) -> solve_out(R,#{});
solve(R,N) ->
    {Out,_}=solve(R,N-1),
    In=group([{M,X-maps:get(S,Out,0.0)} || {S,M,X} <- R]),
    solve_out(R,In).
solve_out(R,In) -> {group([{S,X-maps:get(M,In,0.0)} || {S,M,X} <- R]),In}.
group(KVs) -> maps:map(fun(_,Vs) -> median(Vs) end,maps:groups_from_list(fun({K,_}) -> K end,fun({_,V}) -> V end,KVs)).
median(Vs) ->
    L=lists:sort(Vs),N=length(L),
    case N rem 2 of 1 -> lists:nth(N div 2+1,L); 0 -> (lists:nth(N div 2,L)+lists:nth(N div 2+1,L))/2 end.
round1(X) -> round(X*10)/10.

%% Microphone positions in metres from the two-way distances (ms of travel),
%% by classical scaling; a missing distance is the shortest path through
%% others. Microphones without any distance are left out.
place(Mics,Dist) ->
    Known=[M || M <- Mics,lists:any(fun(N) -> is_map_key({M,N},Dist) end,Mics)],
    N=length(Known),
    case N of
        0 -> #{};
        _ ->
            Ix=lists:zip(lists:seq(1,N),Known),
            D0=#{{I,J} => case I=:=J of true -> 0.0; false -> maps:get({A,B},Dist,infinity) end || {I,A} <- Ix,{J,B} <- Ix},
            D=lists:foldl(fun(K,Acc) -> maps:map(fun({I,J},V) -> min_path(V,maps:get({I,K},Acc),maps:get({K,J},Acc)) end,Acc) end,D0,lists:seq(1,N)),
            M=[[case maps:get({I,J},D) of infinity -> 0.0; V -> -0.5*sq(V/?MS_PER_M) end || J <- lists:seq(1,N)] || I <- lists:seq(1,N)],
            B=centre(M),
            Coords=eigen(B,3),
            maps:from_list([{A,[lists:nth(I,V) || V <- Coords]} || {I,A} <- Ix])
    end.
min_path(V,infinity,_) -> V;
min_path(V,_,infinity) -> V;
min_path(infinity,A,B) -> A+B;
min_path(V,A,B) -> min(V,A+B).
sq(X) -> X*X.
centre(M) ->
    N=length(M),Rows=[lists:sum(R)/N || R <- M],All=lists:sum(Rows)/N,Cols=Rows,
    [[X-RI-CJ+All || {X,CJ} <- lists:zip(R,Cols)] || {R,RI} <- lists:zip(M,Rows)].
%% The K leading axes of a symmetric matrix, each scaled by the square root of
%% its eigenvalue (power iteration with deflation).
eigen(_,0) -> [];
eigen(B,K) ->
    N=length(B),
    V0=[1.0+0.1*I || I <- lists:seq(1,N)],
    V=lists:foldl(fun(_,V) -> unit(mul(B,V)) end,unit(V0),lists:seq(1,200)),
    L=dot(V,mul(B,V)),
    Axis=[X*math:sqrt(max(0.0,L)) || X <- V],
    [Axis|eigen([[Bij-L*Vi*Vj || {Bij,Vj} <- lists:zip(Row,V)] || {Row,Vi} <- lists:zip(B,V)],K-1)].
mul(B,V) -> [dot(Row,V) || Row <- B].
dot(A,B) -> lists:sum([X*Y || {X,Y} <- lists:zip(A,B)]).
unit(V) -> case math:sqrt(dot(V,V)) of N when N > 1.0e-12 -> [X/N || X <- V]; _ -> V end.

%% A separate speaker's lateness from microphones at known positions: r =
%% out + |p - m|/c, fitted for p and out (damped Gauss-Newton from several
%% starts, p within ?SPEAKER_M of the microphones). It needs 4 microphones at
%% least 0.3 m apart; otherwise only d >= 0 and d =< ?SPEAKER_M bound it.
%% A reading that does not fit the others (a reflection, detected instead of
%% the direct sound, arrives late) is left out: in a fit, one more than 3 ms
%% off; in a range, the latest while the readings span more than ?SPEAKER_M.
speaker(Rows) when Rows=:=[] -> error;
speaker(Rows) ->
    Ps=distinct([P || {P,_} <- Rows]),
    case length(Ps) >= 4 of
        false -> range(Rows);
        true ->
            C=[lists:sum([lists:nth(K,P) || P <- Ps])/length(Ps) || K <- [1,2,3]],
            Starts=[add(C,Off) || Off <- [[0,0,0],[4,0,0],[-4,0,0],[0,4,0],[0,-4,0],[0,0,3],[0,0,-3]]],
            {_,P,O}=lists:min([fit_speaker(Rows,S0) || S0 <- Starts]),
            {Worst,Row}=lists:max([{abs(R-O-math:sqrt(dot(sub(P,M),sub(P,M)))*?MS_PER_M),Row} || {M,R}=Row <- Rows]),
            if
                Worst > 3.0 -> speaker(Rows--[Row]);
                true -> case math:sqrt(dot(sub(P,C),sub(P,C))) =< ?SPEAKER_M of true -> {ok,O}; false -> range(Rows) end
            end
    end.
range(Rows) ->
    {Lo,Hi}={lists:max([R || {_,R} <- Rows])-?SPEAKER_M*?MS_PER_M,lists:min([R || {_,R} <- Rows])},
    case Lo > Hi of
        true -> {_,Late}=lists:max([{R,Row} || {_,R}=Row <- Rows]),range(Rows--[Late]);
        false -> {range,Lo,Hi}
    end.
distinct(Ps) -> lists:foldl(fun(P,Acc) -> case lists:any(fun(Q) -> dot(sub(P,Q),sub(P,Q)) < 0.09 end,Acc) of true -> Acc; false -> [P|Acc] end end,[],Ps).
add(A,B) -> [X+Y || {X,Y} <- lists:zip(A,B)].
sub(A,B) -> [X-Y || {X,Y} <- lists:zip(A,B)].
fit_speaker(Rows,P0) ->
    O0=lists:min([R-math:sqrt(dot(sub(P0,M),sub(P0,M)))*?MS_PER_M || {M,R} <- Rows]),
    step(Rows,P0,O0,1.0e-3,60).
sse(Rows,P,O) -> lists:sum([sq(R-O-math:sqrt(dot(sub(P,M),sub(P,M)))*?MS_PER_M) || {M,R} <- Rows]).
step(Rows,P,O,_,0) -> {sse(Rows,P,O),P,O};
step(Rows,P,O,Lambda,N) ->
    Js=[begin Dv=sub(P,M),Dn=max(1.0e-6,math:sqrt(dot(Dv,Dv))),
              {[X/Dn*?MS_PER_M || X <- Dv]++[1.0],R-O-Dn*?MS_PER_M} end || {M,R} <- Rows],
    JtJ=[[lists:sum([lists:nth(I,J)*lists:nth(K,J) || {J,_} <- Js])+case I=:=K of true -> Lambda; false -> 0.0 end || K <- [1,2,3,4]] || I <- [1,2,3,4]],
    Jtr=[lists:sum([lists:nth(I,J)*E || {J,E} <- Js]) || I <- [1,2,3,4]],
    case linsolve(JtJ,Jtr) of
        error -> {sse(Rows,P,O),P,O};
        [Dx,Dy,Dz,Do] ->
            P1=add(P,[Dx,Dy,Dz]),O1=O+Do,
            case sse(Rows,P1,O1) < sse(Rows,P,O) of
                true -> step(Rows,P1,O1,Lambda/3,N-1);
                false -> step(Rows,P,O,Lambda*4,N-1)
            end
    end.
%% Gaussian elimination with partial pivoting.
linsolve(A,B) ->
    Rows=[R++[X] || {R,X} <- lists:zip(A,B)],
    try back(elim(Rows)) catch throw:singular -> error end.
elim([]) -> [];
elim(Rows) ->
    [P|Rest]=lists:sort(fun([X|_],[Y|_]) -> abs(X) >= abs(Y) end,Rows),
    [H|_]=P,
    abs(H) < 1.0e-12 andalso throw(singular),
    Reduced=[[Y-X*Q/H || {X,Y} <- lists:zip(tl(P),tl(R))] || [Q|_]=R <- Rest],
    [P|elim(Reduced)].
back([]) -> [];
back([[H|Row]|Rest]) ->
    Xs=back(Rest),
    {Coef,[C]}=lists:split(length(Row)-1,Row),
    [(C-dot(Coef,Xs))/H|Xs].

%% After a round, this Device corrects its own playback output by what the
%% round measured for it; repeated as other members' readings arrive. The
%% measurement ignores the correction already applied, so each value replaces
%% the last one instead of adding to it.
correction({Result,_}=Input) ->
    case maps:find(maps:get(device,Result),offsets(with_peers(Input))) of
        {ok,#{estimate := Ms}} when abs(Ms)=<500 -> {ok,Ms};
        {ok,Ms} when is_number(Ms),abs(Ms)=<500 -> {ok,Ms};
        _ -> unknown
    end.

%% A member that failed the round played nothing: its slots are silence,
%% so none of them counts as heard, here or in what other members heard.
with_peers({#{round := Id,pairs := Pairs}=Result,Peers}) ->
    Round=maps:get(Id,Peers,#{}),
    Failed=[D || D := failed <- Round],
    Outputs=#{Slot => {D,Ch,maps:get(onboard,P,true),maps:get(bluetooth,P,false)}
              || #{slot := Slot,output_device := D,output_channel := Ch}=P <- Pairs},
    Heard=fun(Arrivals) ->
        [#{slot => Slot,output_device => D,output_channel => Ch,onboard => On,bluetooth => Bt,arrival_ms => Us/1000,ir_snr_db => SNR}
         || [Slot,Us,SNR] <- Arrivals,{D,Ch,On,Bt} <- [maps:get(Slot,Outputs,none)],not lists:member(D,Failed)]
    end,
    Own=[case lists:member(D,Failed) of true -> P#{detected => false,failed => true}; false -> P end
         || #{output_device := D}=P <- Pairs],
    Result#{pairs => Own,failed => Failed,
            peers => [#{device => Device,pairs => Heard(A)} || {Device,A} <- lists:sort(maps:to_list(Round)),A=/=failed]};
with_peers(_) -> null.
read_local() ->
    Home=ba_settings:env("HOME",ba_settings:env("USERPROFILE","")),
    case file:read_file(filename:join([Home,".beamaudio","calibration.json"])) of
        {ok,B} -> try json:decode(B) catch _:_ -> null end;
        _ -> null
    end.
