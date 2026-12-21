%% One-shot controls for a Device's own system-audio publication, by gossip:
%% `playback_step` about the publishing Device, `playback_result` about the
%% Device that asked. Everyone keeps them; only the Device each is about acts.
-module(ba_playback_control).
-behaviour(gen_server).
-behaviour(ba_gossip_owners).
-export([start_link/0,request/3,execute/3,answer/2,validate/1]).
-export([gossip_topic/1,gossip_event/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).

-type direction() :: previous | next | playpause.
-type status() :: done | waiting_for_approval | declined | refused | busy
                | unavailable | unsupported | no_playable_track | automation_denied.
-type event() :: {playback_step,direction(),binary()} | {playback_result,status(),binary() | undefined}.

start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).

request(Peer,Direction,Incarnation) ->
    Payload=#{<<"kind">> => <<"playback_step">>,<<"direction">> => Direction,<<"incarnation">> => Incarnation},
    {playback_step,Step,_}=decode(Payload),true=ba_hex:valid(Peer,64),
    {Public,_}=ba_authentication:identity(),
    case Peer=:=binary:encode_hex(Public) of
        true -> local_step(Step,Incarnation);
        false -> send(Peer,Payload)
    end.

%% The owner's buttons act locally. Remote requests still require consent.
-spec local_step(direction(),binary()) -> ok | {error,atom() | binary()}.
local_step(Direction,Incarnation) ->
    case {maps:is_key(<<"playback_control">>,ba_audio_controls:unavailable()),
          ba_audio_receiver:broadcast_incarnation(),ba_session_scope:whereis(ba_audio_engine)} of
        {false,Incarnation,Engine} when is_pid(Engine) ->
            case ba_audio_engine:command(Engine,#{op => playback_step,direction => atom_to_binary(Direction)}) of
                {ok,#{status := <<"done">>}} -> ok;
                {ok,#{status := Status}} -> {error,message(status(Status),undefined)};
                _ -> {error,unavailable}
            end;
        _ -> {error,unavailable}
    end.

send(Peer,#{<<"kind">> := Kind}=Payload) -> ba_gossip:observe(Peer,Kind,maps:remove(<<"kind">>,Payload)).

%% From gossip (ba_gossip deliver/1): a step for this Device or the result of
%% one it asked for. Revision is when it was signed; a step lives 30 s.
%% Its gossip records (ba_gossip_owners): a step for the publishing Device,
%% acted on once, and the result for the Device that asked.
gossip_topic(<<"playback_step">>=T) -> {playback_step,command,30000,fun(V) -> validate(V#{<<"kind">> => T}) end};
gossip_topic(<<"playback_result">>=T) -> {playback_result,result,60000,fun(V) -> validate(V#{<<"kind">> => T}) end};
gossip_topic(_) -> undefined.

gossip_event({delivered,#{author := A,topic := <<"playback_",_/binary>>=T,value := V,revision := R}}) ->
    execute(A,V#{<<"kind">> => T},R);
gossip_event(_) -> ok.

execute(Peer,Payload,Revision) ->
    Age=max(0,erlang:system_time(millisecond)-Revision),
    Context=#{peer => Peer,deadline => now_ms()+max(0,30000-Age)},
    case ba_session_scope:whereis(?MODULE) of
        undefined -> ok;
        Pid ->
            case process_info(Pid,message_queue_len) of
                {message_queue_len,N} when N<16 -> gen_server:cast(Pid,{remote,decode(Payload),Context});
                _ -> ok
            end
    end.

answer(Id,Allow) ->
    case ba_device_config:answer_action(playback_control,Id,Allow) of
        {ok,#{scope := Scope}=Action} ->
            ba_session_scope:run(Scope,fun() ->
                case ba_session_scope:whereis(?MODULE) of
                    undefined -> {error,request_expired};
                    Pid -> gen_server:cast(Pid,{answer,Allow,Action})
                end
            end);
        Error -> Error
    end.

validate(Payload) -> _=decode(Payload),ok.

-spec decode(map()) -> event().
decode(#{<<"kind">> := <<"playback_step">>,<<"direction">> := Direction,<<"incarnation">> := Inc}=P) ->
    ba_json:exact(P,[<<"kind">>,<<"direction">>,<<"incarnation">>]),
    true=ba_hex:valid(Inc,32),
    {playback_step,direction(Direction),Inc};
decode(#{<<"kind">> := <<"playback_result">>,<<"status">> := Wire}=P) ->
    Status=status(Wire),
    case maps:find(<<"track">>,P) of
        {ok,Track} ->
            done=Status,true=track_text(Track),
            ba_json:exact(P,[<<"kind">>,<<"status">>,<<"track">>]),
            {playback_result,done,Track};
        error ->
            ba_json:exact(P,[<<"kind">>,<<"status">>]),
            {playback_result,Status,undefined}
    end.

-spec direction(binary()) -> direction().
direction(<<"previous">>) -> previous;
direction(<<"next">>) -> next;
direction(<<"playpause">>) -> playpause.

-spec status(binary()) -> status().
status(<<"done">>) -> done;
status(<<"waiting_for_approval">>) -> waiting_for_approval;
status(<<"declined">>) -> declined;
status(<<"refused">>) -> refused;
status(<<"busy">>) -> busy;
status(<<"unavailable">>) -> unavailable;
status(<<"unsupported">>) -> unsupported;
status(<<"no_playable_track">>) -> no_playable_track;
status(<<"automation_denied">>) -> automation_denied.

init([]) -> {ok,#{}}.
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
handle_cast({remote,{playback_step,Direction,Inc},#{peer := Peer,deadline := Until}=Context},S) ->
    Id=binary:encode_hex(crypto:strong_rand_bytes(16)),
    Action=#{id => Id,from => Peer,scope => ba_session_scope:current(),direction => Direction,incarnation => Inc,
             context => Context,deadline => min(Until,now_ms()+30000)},
    Next=case {os:type(),eligible(Action)} of
        {{unix,darwin},true} ->
            case ba_requests:approve(playback_control,Peer,Action) of
                ok -> execute(Action,S);
                {error,Reason} -> reply(Peer,Reason),S
            end;
        {_,false} -> reply(Peer,unavailable),S;
        _ -> reply(Peer,unsupported),S
    end,
    {noreply,Next};
handle_cast({remote,{playback_result,Status,Track},#{peer := Peer}},S) ->
    %% A track change that worked is routine (debug); a refusal or failure is shown.
    ba_chat:notice(playback_control,Peer,message(Status,Track),
                           case Status of done -> debug;_ -> info end),
    {noreply,S};
handle_cast({answer,true,Action},S) -> {noreply,execute(Action,S)};
handle_cast({answer,false,#{from := Peer}},S) -> reply(Peer,declined),{noreply,S};
handle_cast(_,S) -> {noreply,S}.

handle_info(Message,#{engine_request := {Request,Peer}}=S) ->
    case gen_server:check_response(Message,Request) of
        no_reply -> {noreply,S};
        {reply,{ok,Result}} ->
            engine_reply(Peer,Result),{noreply,maps:remove(engine_request,S)};
        _ -> reply(Peer,unavailable),{noreply,maps:remove(engine_request,S)}
    end;
handle_info(_,S) -> {noreply,S}.

execute(#{from := Peer},#{engine_request := _}=S) -> reply(Peer,busy),S;
execute(#{from := Peer,direction := Direction}=Action,S) ->
    case {ba_device_config:policy(playback_control),eligible(Action),ba_session_scope:whereis(ba_audio_engine)} of
        {no,_,_} -> reply(Peer,refused),S;
        {_,true,Engine} when is_pid(Engine) ->
            Request=ba_audio_engine:send_command(Engine,#{op => playback_step,direction => atom_to_binary(Direction)}),
            S#{engine_request => {Request,Peer}};
        _ -> reply(Peer,unavailable),S
    end.

eligible(#{from := Peer,incarnation := Inc,deadline := Until}) ->
    try
        true=now_ms()<Until andalso not ba_exclusions:blocked(Peer),
        {ok,#{local_permissions := Local}}=ba_session:current(),
        true=ba_privileges:has(on_air,Local),
        Inc=:=ba_audio_receiver:broadcast_incarnation()
    catch _:_ -> false end.

engine_reply(Peer,#{status := <<"done">>}=Result) ->
    Payload=#{<<"kind">> => <<"playback_result">>,<<"status">> => <<"done">>},
    Reply=case maps:get(track,Result,undefined) of
        Track when is_binary(Track) ->
            case track_text(Track) of true -> Payload#{<<"track">> => Track};false -> Payload end;
        _ -> Payload
    end,
    send(Peer,Reply);
engine_reply(Peer,#{status := <<"no_playable_track">>}) -> reply(Peer,no_playable_track);
engine_reply(Peer,#{status := <<"automation_denied">>}) -> reply(Peer,automation_denied);
engine_reply(Peer,#{status := <<"unsupported">>}) -> reply(Peer,unsupported);
engine_reply(Peer,_) -> reply(Peer,unavailable).

reply(Peer,Reason) ->
    Status=case Reason of consent_required -> <<"refused">>;_ -> atom_to_binary(Reason) end,
    send(Peer,#{<<"kind">> => <<"playback_result">>,<<"status">> => Status}).

track_text(Track) ->
    is_binary(Track) andalso byte_size(Track)>0 andalso byte_size(Track)=<512
        andalso is_list(unicode:characters_to_list(Track)).

-spec message(status(),binary() | undefined) -> binary().
message(done,Track) when is_binary(Track) -> <<"reports now playing: ",Track/binary>>;
message(done,_) -> <<"sent the playback command to Music">>;
message(waiting_for_approval,_) -> <<"is waiting for approval to control playback">>;
message(declined,_) -> <<"declined the playback request">>;
message(refused,_) -> <<"does not allow playback requests">>;
message(busy,_) -> <<"already has a playback request in progress">>;
message(unsupported,_) -> <<"does not support playback control on this platform">>;
message(no_playable_track,_) -> <<"has no supported Music track playing on the captured output">>;
message(automation_denied,_) -> <<"needs macOS Automation permission to control Music">>;
message(unavailable,_) -> <<"could not control playback. Check that it is still broadcasting">>.

now_ms() -> erlang:monotonic_time(millisecond).
