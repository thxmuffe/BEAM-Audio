%% Best-effort crash summaries, using the existing chat worker. A crash (an
%% exception: badmatch, case_clause, timeout...) is a bug and goes to Session
%% chat; a worker that stops itself with a reason of its own (owner_down,
%% authorization_expired, engine_setup_timeout...) does so by design and is a
%% debug entry, shown only when chat shows debug messages. Logger calls
%% log/2 on the reporting process: never wait for chat, a peer, or a timeout here.
-module(swarm_crash_notices).
-behaviour(logger_handler).
-export([log/2]).

log(Event,#{config := #{recipient := Pid}}) ->
    Target=case swarm_session_scope:whereis(swarm_chat) of undefined -> Pid;P -> P end,
    case notice(Event) of
        none -> ok;
        {Kind,Text} ->
            case process_info(Target,message_queue_len) of
                {message_queue_len,N} when N<16 -> Target ! {Kind,Text};
                _ -> ok
            end
    end,
    ok.

notice(#{msg := {report,#{label := {supervisor,child_terminated},report := Report}}}) ->
    Supervisor=proplists:get_value(supervisor,Report),
    Reason=proplists:get_value(reason,Report),
    Offender=proplists:get_value(offender,Report,[]),
    Module=case proplists:get_value(mfargs,Offender) of
        {M,_,_} when is_atom(M) -> M;
        _ -> proplists:get_value(id,Offender)
    end,
    case own_supervisor(Supervisor) andalso is_atom(Module) andalso abnormal(Reason) of
        true ->
            %% Never include exception terms, process state, arguments or IDs.
            Tag=reason_tag(Reason),
            Kind=case Tag of error -> swarm_debug_notice;_ -> swarm_crash_notice end,
            {Kind,<<"System: ",(atom_to_binary(Module))/binary," stopped (",
              (atom_to_binary(case Tag of error -> reason_name(Reason);_ -> Tag end))/binary,").">>};
        false -> none
    end;
notice(_) -> none.

%% What our own supervisors run is ours, whichever layer or product it is from.
own_supervisor({global,{swarm_session,_,_,Name}}) -> own_name(Name);
own_supervisor({_,Name}) -> own_name(Name);
own_supervisor(Name) -> own_name(Name).
own_name(Name) when is_atom(Name) ->
    Text=atom_to_list(Name),
    lists:prefix("ba_",Text) orelse lists:prefix("swarm_",Text);
own_name(_) -> false.
abnormal(normal) -> false;
abnormal(shutdown) -> false;
abnormal({shutdown,_}) -> false;
abnormal(_) -> true.
%% A reason of its own: its name, never its terms.
reason_name(Reason) when is_atom(Reason) -> Reason;
reason_name(Reason) when is_tuple(Reason),is_atom(element(1,Reason)) -> element(1,Reason);
reason_name(_) -> stopped.
reason_tag({{Tag,_},_}) -> reason_tag(Tag);
reason_tag({Tag,_}) -> reason_tag(Tag);
reason_tag(Tag) ->
    case lists:member(Tag,[badarg,badmatch,badkey,badmap,function_clause,case_clause,
                          if_clause,try_clause,else_clause,badarith,badfun,badarity,badrecord,
                          undef,noproc,timeout,killed,system_limit]) of
        true -> Tag;
        false -> error
    end.
