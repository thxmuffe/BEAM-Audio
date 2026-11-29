%% A Device holds privileges; there are no roles (PLAN 4d). Privileges are
%% conventions Devices keep, not checked by others: a Device asks for one, a
%% Device holding `grant` gives it, and the Device then promises what it holds
%% (gossip topic `privileges`). Nobody verifies another Device's promise; the
%% invitation is the boundary. Signed wire constants keep their established
%% spelling; Device-facing names are grant, on_air and kick_everyone.
%% kick_everyone asks Devices (one or all) to leave; anyone may rejoin with
%% the permanent invitation. Its wire constant stays end_session.
-module(ba_session_privileges).
-export([wire/1,parse/1,names/1,valid/1,has/2,promised/0,promised/1,holders/1,creator/0,may_publish/2]).

wire(grant) -> <<"owner">>;
wire(on_air) -> <<"stream_publish">>;
wire(kick_everyone) -> <<"end_session">>.

%% Device-API name to wire constant.
parse(<<"grant">>) -> wire(grant);
parse(<<"on_air">>) -> wire(on_air);
parse(<<"kick_everyone">>) -> wire(kick_everyone).
names(Wires) -> lists:sort([name(W) || W <- Wires]).
name(<<"owner">>) -> <<"grant">>;
name(<<"stream_publish">>) -> <<"on_air">>;
name(<<"end_session">>) -> <<"kick_everyone">>.

%% A sorted list of distinct privilege wire constants.
valid(Wires) ->
    is_list(Wires) andalso lists:usort(Wires)=:=Wires andalso
        lists:all(fun(W) -> lists:member(W,creator()) end,Wires).
has(Privilege,Wires) -> lists:member(wire(Privilege),Wires).

%% What every Device promises it holds: #{Device => Wires}, from gossip.
promised() -> maps:map(fun(_,#{<<"held">> := Held}) -> Held end,ba_session_gossip:values(<<"privileges">>)).
promised(Device) -> maps:get(Device,promised(),[]).
holders(Privilege) -> [D || {D,Held} <- maps:to_list(promised()),has(Privilege,Held)].

%% Creating a Session is the one grant nobody gives.
creator() -> lists:sort([wire(grant),wire(on_air),wire(kick_everyone)]).

%% A microphone may always contribute; any other Source needs on_air.
may_publish(_,<<"microphone">>) -> true;
may_publish(Wires,_) -> has(on_air,Wires).
