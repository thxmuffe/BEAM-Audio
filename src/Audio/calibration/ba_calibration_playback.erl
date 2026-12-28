%% One round on a Device without a calibration controller: it plays its part
%% so that others can measure it. It never opens the microphone, plans a round
%% or changes its own delay. The plan comes from another member.
-module(ba_calibration_playback).
-behaviour(gen_server).
-export([receive_record/3,start_link/1]).
-ifdef(TEST).
-export([role/1]).
-endif.
-export([init/1,handle_continue/2,handle_info/2,handle_call/3,handle_cast/2,terminate/2]).
-define(OPEN,20000).
-define(RETRY,2000).

receive_record(Author,Id,#{<<"members">> := Members}=V) ->
    case ba_calibration_player:invited(Author,Members) of
        {ok,Self} ->
            case ba_calibration_player:join(?MODULE,role(swarm_device_config:calibration_role()),#{id => Id,self => Self,members => Members,sound => ba_calibration_player:sound(V)}) of
                ok -> ok;
                {error,Reason} -> ba_calibration_player:decline(Id,Self,Reason)
            end;
        no -> ok
    end;
receive_record(Author,Id,#{<<"start_ms">> := _}=Plan) -> ba_calibration_player:forward(Author,Id,Plan);
receive_record(_,_,_) -> ok.

%% Never the microphone, even where it is allowed.
role(skip) -> skip;
role(_) -> speaker.

%% One round at a time, whichever kind.
start_link(S) -> gen_server:start_link(swarm_session_scope:registration(ba_local_calibration),?MODULE,S,[]).
init(S) ->
    process_flag(trap_exit,true),
    {ok,S,{continue,open}}.

handle_continue(open,#{id := Id,self := Self,members := Members}=S) ->
    maybe
        speaker ?= role(swarm_device_config:calibration_role()),
        {ok,E} ?= ba_calibration_player:acquire(Self,speaker),
        ok=ba_audio_engine:hold_clock(E),
        ba_calibration_player:event(started,Id,#{members => length(Members)}),
        %% Through every planner's turn.
        erlang:send_after(ba_calibration_player:patience(length(Members)),self(),timeout),
        erlang:send_after(?OPEN,self(),open_timeout),
        {noreply,S#{engine => E,opening => ba_calibration_player:open(E,speaker,maps:get(sound,S,sweep))}}
    else
        _ -> fail(S,<<"Cannot acquire the speakers.">>)
    end.

handle_info(timeout,#{playing := true}=S) -> {noreply,S};
handle_info(timeout,#{opening := _}=S) -> erlang:send_after(?RETRY,self(),timeout),{noreply,S};
handle_info(timeout,S) -> fail(S,<<"No calibration plan arrived.">>);
handle_info(open_timeout,#{opening := _}=S) -> fail(S,<<"The speakers did not open in time.">>);
handle_info(open_timeout,S) -> {noreply,S};
handle_info({'DOWN',_,process,_,_},S) -> fail(maps:remove(engine,S),<<"Audio engine stopped.">>);
handle_info({round,Id,_,#{<<"start_ms">> := _}},#{id := Id,opening := _}=S) ->
    fail(S,<<"The round started before the speakers here were open.">>);
handle_info({round,Id,_,#{<<"start_ms">> := _}=Plan},#{id := Id,format := _}=S) when not is_map_key(playing,S) ->
    play(Plan,S);
handle_info({round,_,_,_},S) -> {noreply,S};
handle_info(Msg,#{opening := Ref,id := Id,self := Self}=S) ->
    case gen_server:check_response(Msg,Ref) of
        {reply,{ok,#{output_channels := 0}}} ->
            ba_calibration_player:missing_hardware(Id,Self),
            {stop,normal,maps:remove(engine,S)};
        {reply,{ok,Format}} ->
            ba_calibration_player:tell_entry(Id,Self,Format),
            {noreply,(maps:remove(opening,S))#{format => Format}};
        {reply,{error,Reason}} -> fail(maps:remove(engine,S),Reason);
        {error,_} -> fail(maps:remove(engine,S),<<"Audio engine stopped.">>);
        no_reply -> {noreply,S}
    end;
handle_info(switch,#{engine := E}=S) ->
    case ba_calibration_player:switch(E) of
        {ok,_} -> {noreply,S};
        {error,Reason} -> fail(S,Reason)
    end;
handle_info(stop,#{engine := E,id := Id,self := Self}=S) ->
    Closed=maps:remove(engine,S),
    case ba_calibration_player:stop(E) of
        {ok,_} -> ba_calibration_player:played(Id,Self),{stop,normal,Closed};
        {error,Reason} -> fail(Closed,Reason)
    end;
handle_info(_,S) -> {noreply,S}.

%% Repeats the plan, as every member does: not all are each other's neighbours.
play(Plan,#{id := Id,self := Self,engine := E,format := #{output_channels := N},members := [Starter|_]}=S) ->
    ba_calibration_player:publish(Id,Plan),
    maybe
        {ok,Turn} ?= ba_calibration_player:schedule(E,maps:get(sound,S,sweep),Self,Plan,N,#{}),
        ok ?= ba_calibration_player:play(E,Turn,Id,Starter,""),
        ba_calibration_player:notice(Self,<<"is playing calibration sounds without recording.">>),
        {noreply,S#{playing => true}}
    else
        {error,Reason} -> fail(S,Reason)
    end.

handle_call({revoke_permissions,_},_,S) -> {stop,normal,ok,S};
handle_call(_,_,S) -> {reply,{error,unknown_call},S}.
handle_cast(_,S) -> {noreply,S}.
terminate(_,S) -> ba_calibration_player:close(S).

fail(#{id := Id,self := Self}=S,Reason) ->
    ba_calibration_player:failed(Id,Self,Reason),
    {stop,normal,S}.
