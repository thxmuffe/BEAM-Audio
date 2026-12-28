%% Optional application callbacks. A standalone Swarm has no extra Session operations.
-module(swarm_session_policy).
-export([join_consent/0,init/0,session_changed/1,handle_call/3,handle_cast/2,folded/2]).
-callback join_consent() -> #{atom() => boolean()}.
-callback init() -> term().
-callback session_changed(map()) -> term().
-callback handle_call(term(),gen_server:from(),map()) -> {reply,term(),map()}.
-callback handle_cast(term(),map()) -> {noreply,map()}.
-callback folded(binary(),map()) -> term().

join_consent() -> #{}.
init() -> ok.
session_changed(_) -> ok.
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
handle_cast(_,S) -> {noreply,S}.
folded(_,_) -> ok.
