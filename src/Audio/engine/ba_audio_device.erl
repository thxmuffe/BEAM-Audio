%% One native control connection per Device. Each Session controller gets a
%% fresh context for its lifetime, even when rejoining the same Session.
-module(ba_audio_device).
-behaviour(gen_server).
-export([start_link/0,attach/2,send/2,detach/1,choose_speaker/1,speaker/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,format_status/1]).

start_link() -> gen_server:start_link({local,?MODULE},?MODULE,[],[]).
attach(Target,Opts) ->
    {ok,Pid,Crash}=gen_server:call(?MODULE,{attach,Target,Opts}),
    monitor(process,Pid),
    {shared,Pid,Crash}.
send(Pid,Command) -> gen_server:cast(Pid,{command,self(),Command}).
detach(Pid) -> gen_server:cast(Pid,{detach,self()}).
%% The speaker this Device plays on: an output's ID, or <<>> to follow the OS
%% default. Kept across restarts, until the person changes the OS default: the
%% newest choice wins, wherever it was made. On an iPhone a choice only opens iOS's own list.
speaker() -> swarm_settings:get(speaker_output,<<>>).
choose_speaker(Id) when is_binary(Id) ->
    [ok=swarm_settings:put(speaker_output,Id) || swarm_settings:env("BA_PLATFORM","")=/="ios"],
    gen_server:cast(?MODULE,{choose_speaker,Id}).

init([]) ->
    process_flag(trap_exit,true),
    {ok,#{}}.

handle_call({attach,Target,Opts},{Pid,_},State) ->
    case connect(Target,Opts,State) of
        {ok,#{clients := Clients,crash := Crash}=S} ->
            Ref=monitor(process,Pid),
            Context=erlang:unique_integer([positive]),
            {reply,{ok,self(),Crash},S#{clients := Clients#{Pid => {Ref,Context}}}};
        {error,Reason} -> {reply,{error,Reason},State}
    end.

connect(Target,_,#{target := Target}=S) -> {ok,S};
connect(_,_,#{target := _}) -> {error,engine_host_changing};
connect(Target,Opts,_) ->
    try ba_audio_engine_transport:connect(Target,Opts) of
        {Kind,Port,Crash} ->
            {ok,#{kind => Kind,port => Port,crash => Crash,target => Target,clients => #{}}}
    catch error:Reason -> {error,Reason} end.

handle_cast({command,Pid,C},#{clients := Clients}=S) when is_map_key(Pid,Clients) ->
    {_,Context}=maps:get(Pid,Clients),
    transmit(C#{context => Context},S);
handle_cast({detach,Pid},S) -> detach_client(Pid,S);
handle_cast({choose_speaker,Id},S) -> choose(Id,S);
handle_cast(_,S) -> {noreply,S}.

handle_info(choose_speaker,S) -> choose(speaker(),S);
handle_info({'DOWN',Ref,process,Pid,_},#{clients := Clients}=S) ->
    case maps:find(Pid,Clients) of
        {ok,{Ref,_}} -> detach_client(Pid,S);
        _ -> {noreply,S}
    end;
handle_info({Port,{data,B}},#{port := Port}=S) -> route(binary_to_term(B),S);
handle_info({tcp,Port,B},#{port := Port}=S) -> route(binary_to_term(B),S);
handle_info({Port,{exit_status,Status}},#{port := Port}=S) -> disconnected({exit_status,Status},S);
handle_info({'EXIT',Port,_},#{port := Port}=S) -> disconnected(closed,S);
handle_info({tcp_closed,Port},#{port := Port}=S) -> disconnected(closed,S);
handle_info({tcp_error,Port,_},#{port := Port}=S) -> disconnected(closed,S);
handle_info(_,S) -> {noreply,S}.

%% The engine learns the speaker before anything plays, and hears it again when
%% outputs came, went or the default moved: it then moves to the right one.
route(#{op := <<"hello">>,event := <<"ok">>,context := _}=Event,S) ->
    {noreply,Next}=deliver(Event,S),
    choose(speaker(),Next);
route(#{event := <<"outputs_changed">>},S) -> choose(speaker(),S);
route(#{op := <<"choose_output">>,event := <<"error">>,error := Reason},S) ->
    logger:info("Speaker not opened: ~ts; trying again",[Reason]),
    erlang:send_after(1000,self(),choose_speaker),
    {noreply,S};
route(#{op := <<"choose_output">>}=Event,S) ->
    [ba_session_alignment:output(Id,Name) || #{output := Id,output_name := Name} <- [Event]],
    case {maps:get(default,Event,<<>>),maps:get(default,S,<<>>)} of
        {<<>>,_} -> {noreply,S};
        {New,Old} when Old=:=New;Old=:= <<>> -> {noreply,S#{default => New}};
        {New,_} ->
            ok=swarm_settings:put(speaker_output,<<>>),
            choose(<<>>,S#{default => New})
    end;
route(#{context := _}=Event,S) -> deliver(Event,S);
route(#{event := Name}=Event,#{clients := Clients}=S)
        when Name=:=<<"audio_notice">>;Name=:=<<"capture_output_changed">>;Name=:=<<"volume_key">> ->
    [Pid ! {self(),{audio_event,Event}} || Pid <- maps:keys(Clients)],
    {noreply,S};
route(#{op := <<"hello">>},S) -> disconnected(closed,S);
route(_,S) -> {noreply,S}.

deliver(#{context := Context}=Event,#{clients := Clients}=S) ->
    [Pid ! {self(),{audio_event,maps:remove(context,Event)}} ||
        {Pid,{_,Id}} <- maps:to_list(Clients),Id=:=Context],
    {noreply,S}.

choose(Id,#{port := _}=S) -> transmit(#{context => 0,op => choose_output,id => 0,output => Id},S);
choose(_,S) -> {noreply,S}.

transmit(C,#{kind := Kind,port := Port}=S) ->
    try ba_audio_engine_transport:send(Kind,Port,C) of
        ok -> {noreply,S};
        {error,_} -> disconnected(closed,S)
    catch error:badarg -> disconnected(closed,S) end.

detach_client(Pid,#{clients := Clients}=S) when is_map_key(Pid,Clients) ->
    {{Ref,Context},Rest}=maps:take(Pid,Clients),
    demonitor(Ref,[flush]),
    case map_size(Rest) of
        0 -> close(S),{noreply,#{}};
        _ -> transmit(#{context => Context,op => close_context,id => 0},S#{clients := Rest})
    end;
detach_client(_,S) -> {noreply,S}.

disconnected(Reason,#{clients := Clients}=S) ->
    maps:foreach(fun(Pid,{Ref,_}) ->
        demonitor(Ref,[flush]),
        Pid ! {self(),Reason}
    end,Clients),
    close(S),
    {noreply,#{}}.

close(#{kind := Kind,port := Port}) -> ba_audio_engine_transport:close(Kind,Port);
close(_) -> ok.
terminate(_,S) -> close(S).
format_status(_) -> #{}.
