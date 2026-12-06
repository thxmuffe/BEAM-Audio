%% Test-only trace for a disposable Device. Persist control metadata and
%% native counters, with no audio, keys, or ICE descriptions.
-module(ba_stream_trace).
-export([start/1,sample/0,start_sampling/1,stop/0]).

start(Path) ->
    Parent=self(),
    {Tracer,Monitor}=spawn_monitor(fun() ->
        {ok,File}=file:open(Path,[write,raw,binary,exclusive,{delayed_write,65536,100}]),
        Parent ! {self(),ready},
        record(File)
    end),
    receive {Tracer,ready} -> ok;{'DOWN',Monitor,process,Tracer,Reason} -> error(Reason) end,
    Trace=trace:session_create(?MODULE,Tracer,[]),
    trace_call(Trace,ba_gossip_record,sign,['$1','$2','_',{'$3','$4','$5'},'$6'],
        {gossip_sent,'$2','$3','$4','$5','$6'}),
    %% Measure queue time between discovery and the gossip worker.
    trace_call(Trace,ba_gossip,direct,['$1','_',#{<<"search">> => '$2',<<"depth">> => '$3'},'_'],
        {seek_submitted,'$1','$2','$3'}),
    trace_call(Trace,ba_gossip,receive_record,
        ['$1','_','$2','_',#{author => '$3',subject => '$4',topic => '$5',value => '$6',revision => '$7'},'_','_'],
        {gossip_received,'$1','$2','$3','$4','$5','$6','$7'}),
    trace_call(Trace,ba_gossip,rejected,['_'],gossip_rejected),
    1=trace:function(Trace,{ba_gossip,handle_cast,2},[
        {[{view,#{neighbours => '$1'}},'_'],[],[{message,{{neighbours,'$1'}}}]},
        {[{direct,'$1','_',#{<<"search">> => '$2',<<"depth">> => '_'},'_'},'_'],[],
            [{message,{{seek_started,'$1','$2'}}},{return_trace}]}],[local]),
    trace_calls(Trace,ba_audio_engine,event,2,[
        {[#{event => <<"duplicate_observations">>,observations => '$1',dropped => '$2'},'_'],[],{duplicates,'$1','$2'}},
        {[#{op => <<"disconnect">>,connection => #{conn => '$1',audio_sent => '$2',audio_send_errors => '$3'}},'_'],
            [],{connection_closed,'$1','$2','$3'}}]),
    trace_call(Trace,ba_audio_receiver,on_info,[{audio_fresh,'$1','$2'},'_'],{audio_fresh,'$1','$2'}),
    trace_call(Trace,ba_media_session,input_ready,[#{role => receiver,open => true,ssrc => '$1',attempt => '$2'}],
        {speaker_open,'$1','$2'}),
    trace_call(Trace,ba_media_session,terminate,
        ['$1',#{role => '$2',peer => '$3',attempt => '$4'}],{stream_deleted,'$1','$2','$3','$4'}),
    trace_call(Trace,ba_media_session,send_routes,
        [#{role => provider,peer => '$1',attempt => '$2',conn => '$3',path => '$4'}],
        [{'=/=','$4',none},{'=/=','$4',failed}],{provider_connection,'$1','$2','$3'}),
    trace_calls(Trace,ba_media_session,handle_cast,2,[
        {[{flow,'$1'},#{held => '$2',role => provider,peer => '$3',attempt => '$4'}],
            [{'=/=','$1','$2'}],{stream_flow,'$1','$3','$4'}},
        {[{flow,true},'$1'],
            [{'=:=',{map_get,role,'$1'},provider},{'not',{is_map_key,held,'$1'}}],
            {stream_flow,true,{map_get,peer,'$1'},{map_get,attempt,'$1'}}}]),
    1=trace:function(Trace,{ba_media_session,init,1},
        [{[#{role => '$1',peer => '$2',attempt => '$3'}],[],
          [{message,{{stream_start,'$1','$2','$3'}}},{return_trace}]}],[local]),
    _=trace:process(Trace,all,true,[call,arity,timestamp]),
    put(?MODULE,{Trace,Tracer,Monitor}),#{ok => true}.

trace_call(Trace,Module,Function,Args,Message) -> trace_call(Trace,Module,Function,Args,[],Message).
trace_call(Trace,Module,Function,Args,Guards,Message) ->
    trace_calls(Trace,Module,Function,length(Args),[{Args,Guards,Message}]).
trace_calls(Trace,Module,Function,Arity,Clauses) ->
    {module,Module}=code:ensure_loaded(Module),
    Spec=[{Args,Guards,[{message,trace_message(Message)}]} || {Args,Guards,Message} <- Clauses],
    1=trace:function(Trace,{Module,Function,Arity},Spec,[local]).

trace_message(Message) when is_tuple(Message) -> {Message};
trace_message(Message) -> Message.

sample() ->
    {_,Tracer,_}=get(?MODULE),
    sample(Tracer).

start_sampling(Duration) ->
    {_,Tracer,_}=get(?MODULE),
    Deadline=erlang:monotonic_time(millisecond)+Duration,
    Sampler=ba_session_scope:spawn(fun() ->
        receive after rand:uniform(1000)-1 -> ok end,
        sample_until(Tracer,Deadline)
    end),
    put(audio_sampler,Sampler),#{ok => true}.

sample_until(Tracer,Deadline) ->
    case erlang:monotonic_time(millisecond)<Deadline of
        true -> sample(Tracer),receive after 1000 -> ok end,sample_until(Tracer,Deadline);
        false -> ok
    end.

sample(Tracer) ->
    Engine=ba_session_scope:whereis(ba_audio_engine),
    {Status,StatusTiming}=native(Engine,status),
    {Levels,LevelsTiming}=native(Engine,levels),
    Sample=#{engine => pid(Engine),
        status => Status,levels => Levels,native_timing => #{status => StatusTiming,levels => LevelsTiming},
        capture => ba_audio_capture:status(broadcast)},
    Tracer ! {sample,erlang:system_time(microsecond),Sample},
    #{ok => true,value => Sample}.

native(undefined,_) -> {null,#{state => unavailable}};
native(Engine,Op) ->
    Started=erlang:monotonic_time(microsecond),
    {Value,State,Timing}=try ba_audio_engine:timed_command(Engine,#{op => Op},500) of
        {{ok,Reply},T} -> {Reply,ok,T#{native_execution_us => maps:get(native_execution_us,Reply,null)}};
        {{error,Reason},T} -> {#{error => printable(Reason)},error,T}
    catch exit:Reason -> {#{error => printable(Reason)},error,#{}} end,
    {Value,Timing#{state => State,elapsed_us => erlang:monotonic_time(microsecond)-Started}}.

stop() ->
    case erase(audio_sampler) of undefined -> ok;Sampler -> exit(Sampler,kill) end,
    {Trace,Tracer,Monitor}=erase(?MODULE),
    _=trace:process(Trace,all,false,[call]),
    Tracer ! {stop,Trace},
    receive
        {'DOWN',Monitor,process,Tracer,normal} -> trace:session_destroy(Trace),#{ok => true};
        {'DOWN',Monitor,process,Tracer,Reason} -> error(Reason)
    after 10000 -> error(trace_flush_timeout) end.

record(File) ->
    receive
        {stop,Trace} -> drain(File,trace:delivered(Trace,all));
        Event -> write(File,Event),record(File)
    end.
drain(File,Ref) ->
    receive
        {trace_delivered,all,Ref} -> ok=file:close(File);
        Event -> write(File,Event),drain(File,Ref)
    end.

write(File,{sample,Us,Sample}) -> line(File,Sample#{event => sample,at_us => Us});
write(File,{trace_ts,Pid,call,_MFA,Details,{Mega,Sec,Us}}) ->
    line(File,(event(Details))#{pid => pid(Pid),at_us => (Mega*1000000+Sec)*1000000+Us});
write(File,{trace_ts,Pid,return_from,{ba_media_session,init,1},Return,{Mega,Sec,Us}}) ->
    Result=case Return of {ok,_} -> stream_created;{ok,_,_} -> stream_created;_ -> stream_start_failed end,
    line(File,#{event => Result,pid => pid(Pid),at_us => (Mega*1000000+Sec)*1000000+Us});
write(File,{trace_ts,Pid,return_from,{ba_gossip,Function,_},_,{Mega,Sec,Us}}) ->
    line(File,#{event => gossip_handler_finished,handler => Function,pid => pid(Pid),
        at_us => (Mega*1000000+Sec)*1000000+Us});
write(_,_) -> ok.

line(File,Event) -> ok=file:write(File,[json:encode(Event),$\n]).
pid(undefined) -> null;
pid(Pid) -> list_to_binary(pid_to_list(Pid)).
printable(Term) -> iolist_to_binary(io_lib:format("~0p",[Term])).

event({gossip_sent,Author,Subject,Topic,Value,Revision}) ->
    (gossip(Author,Subject,Topic,Value,Revision))#{event => gossip_sent};
event({gossip_received,Channel,Peer,Author,Subject,Topic,Value,Revision}) ->
    (gossip(Author,Subject,Topic,Value,Revision))#{event => gossip_received,via => printable(Channel),peer => Peer};
event(gossip_rejected) -> #{event => gossip_rejected};
event({seek_submitted,Peer,Search,Depth}) ->
    #{event => seek_submitted,peer => Peer,search => Search,depth => Depth};
event({seek_started,Peer,Search}) ->
    #{event => gossip_handler_started,handler => handle_cast,peer => Peer,search => Search};
event({neighbours,Peers}) -> #{event => neighbours,peers => Peers};
event({duplicates,Rows,Dropped}) -> #{event => duplicates,observations => Rows,dropped => Dropped};
event({connection_closed,Conn,Sent,Errors}) ->
    #{event => connection_closed,conn => Conn,audio_sent => Sent,audio_send_errors => Errors};
event({provider_connection,Peer,Attempt,Conn}) ->
    #{event => provider_connection,peer => Peer,attempt => Attempt,conn => Conn};
event({audio_fresh,Worker,Fresh}) -> #{event => audio_fresh,worker => pid(Worker),fresh => Fresh};
event({speaker_open,Ssrc,Attempt}) -> #{event => speaker_open,ssrc => Ssrc,attempt => Attempt};
event({stream_start,Role,Peer,Attempt}) -> #{event => stream_start,role => Role,peer => Peer,attempt => Attempt};
event({stream_deleted,Reason,Role,Peer,Attempt}) ->
    #{event => stream_deleted,reason => printable(Reason),role => Role,peer => Peer,attempt => Attempt};
event({stream_flow,Held,Peer,Attempt}) ->
    #{event => stream_flow,held => Held,peer => Peer,attempt => Attempt}.

gossip(Author,Subject,Topic,Value,Revision) ->
    #{author => Author,subject => Subject,topic => Topic,revision => Revision,
      value => case Value of
          M when is_map(M) -> maps:with([<<"kind">>,<<"attempt">>,<<"incarnation">>,<<"origin">>,
              <<"search">>,<<"depth">>,<<"status">>,<<"observation">>,<<"held">>,<<"reason">>,
              <<"ssrc">>,<<"refused">>,<<"count">>,<<"sum_ns">>,<<"response_ms">>,<<"automatic">>,<<"started">>],M);
          null -> null;
          _ -> redacted
      end}.
