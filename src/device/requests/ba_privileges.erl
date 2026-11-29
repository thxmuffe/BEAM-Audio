%% A Device holds privileges; there are no roles (PLAN 4d). Privileges are
%% conventions Devices keep, not checked by others: a Device asks for one on
%% the request board, a Device holding `grant` gives it with a request, and
%% the Device then promises what it holds (gossip topic `privileges`). Nobody
%% verifies another Device's promise; the invitation is the boundary.
%% kick_everyone asks Devices (one or all) to leave; anyone may rejoin with the
%% permanent invitation.
%%
%% The functions on a state map run inside this Device's Session process
%% (ba_session), which owns `held` (this Device's privileges) and `board` (its
%% copy of the request board).
-module(ba_privileges).
-export([wire/1,parse/1,names/1,valid/1,has/2,promised/0,promised/1,holders/1,creator/0,may_publish/2]).
-export([request/1,give/2,take/2,decline/2,set/2]).
-export([holds/2,grant_holders/1,request_in/2,decline_in/3,change_in/4,set_in/3,set_held/3,
         promise_held/1,open_requests/1,board_in/2]).

%% Signed wire constants keep their established spelling; Device-facing names
%% are grant, on_air and kick_everyone.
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
promised() -> maps:map(fun(_,#{<<"held">> := Held}) -> Held end,ba_gossip:values(<<"privileges">>)).
promised(Device) -> maps:get(Device,promised(),[]).
holders(Privilege) -> [D || {D,Held} <- maps:to_list(promised()),has(Privilege,Held)].

%% Creating a Session is the one grant nobody gives.
creator() -> lists:sort([wire(grant),wire(on_air),wire(kick_everyone)]).

%% A microphone may always contribute; any other Source needs on_air.
may_publish(_,<<"microphone">>) -> true;
may_publish(Wires,_) -> has(on_air,Wires).

%% ---- Asked of this Device's Session process ---------------------------------------------
request(Wire) -> call({request_privilege,Wire}).
give(Device,Wire) -> call({change,true,Device,Wire}).
take(Device,Wire) -> call({change,false,Device,Wire}).
decline(Device,Wire) -> call({decline,Device,Wire}).
%% Sets a Device's privileges to exactly those listed.
set(Device,Wires) -> call({grant,Device,Wires}).
call(Request) -> gen_server:call(ba_session_scope:ref(ba_session),Request).

%% ---- Inside the Session process -----------------------------------------------------------
holds(Privilege,#{state := authorized,held := Held}) -> has(Privilege,Held);
holds(_,_) -> false.
%% Grant holders: those that promise grant, and this Device by what it holds.
grant_holders(#{id := Id}=S) ->
    lists:usort([Id || holds(grant,S)]++[D || D <- holders(grant),D=/=Id]).

%% Every privilege is requested. A grant holder's own request needs no one else;
%% anyone else posts a signed request on the board, which spreads by gossip.
request_in(Wire,#{id := Id}=S) ->
    case holds(grant,S) of
        true -> {ok,set_held(Wire,true,S)};
        false ->
            Entry = ba_request_board:request(maps:get(session,S),Id,maps:get(join,S),Wire,maps:get(private,S)),
            Result = post(Entry,S),
            chat({privilege_requested,Id,Wire}),
            Result
    end.
%% A grant holder's decline is a signed board entry, so every copy closes it.
decline_in(Device,Wire,S) ->
    case holds(grant,S) of
        true -> {ok,answer(decline,Device,Wire,S)};
        false -> {{error,grant_required},S}
    end.
%% A grant holder gives or takes a privilege with a request the Device
%% follows; any Device may give up its own.
change_in(Held,Device,Wire,#{id := Id}=S) ->
    case {Device=:=Id,holds(grant,S)} of
        {true,Grant} when Grant;not Held -> {ok,set_held(Wire,Held,S)};
        {false,true} ->
            case ba_hex:valid(Device,64) of
                %% Giving answers the open requests for it, on every copy.
                true ->
                    Reply = ba_session_control:session_request([Device],
                        #{<<"kind">> => <<"privilege">>,<<"privilege">> => Wire,<<"held">> => Held}),
                    {Reply,case Held of true -> answer(granted,Device,Wire,S);false -> S end};
                false -> {{error,unknown_device},S}
            end;
        _ -> {{error,grant_required},S}
    end.
set_in(Device,Wires,S) ->
    case holds(grant,S) andalso is_list(Wires) of
        false -> {{error,invalid_grant},S};
        true ->
            Current = case Device=:=maps:get(id,S) of true -> maps:get(held,S);false -> promised(Device) end,
            lists:foldl(fun(W,{_,Acc}) ->
                case lists:member(W,Wires)=:=lists:member(W,Current) of
                    true -> {ok,Acc};
                    false -> change_in(lists:member(W,Wires),Device,W,Acc)
                end
            end,{ok,S},creator())
    end.

%% This Device's own privileges: changed, promised and saved.
set_held(Wire,Held,#{held := Old}=S) ->
    New = case Held of true -> lists:usort([Wire|Old]);false -> lists:delete(Wire,Old) end,
    case New=:=Old of
        true -> S;
        false -> ba_session:changed(promise_held(S#{held := New}))
    end.
%% Only a Device that holds, or held, a privilege promises: the many with none
%% make no record. Giving up the last one is promised, replacing the old one.
promise_held(#{id := Id,held := Held}=S) ->
    case Held=/=[] orelse maps:is_key(Id,ba_gossip:values(<<"privileges">>)) of
        true -> ba_gossip:promise(<<"privileges">>,#{<<"held">> => Held});
        false -> ok
    end,S.

%% ---- Request board ---------------------------------------------------------------------
%% Every Device's promised privileges, with this Device's own as it holds them.
held_all(#{id := Id,held := Held}) -> (promised())#{Id => Held}.
%% Open requests from this Device's copy of the board.
open_requests(S) ->
    maps:map(fun(_,Wires) -> names(Wires) end,ba_request_board:open(maps:get(board,S),held_all(S))).
%% Board entries from gossip: keep the valid new ones and act on them.
board_in(Packets,S) ->
    {New,Board} = ba_request_board:merge(Packets,board_context(S),maps:get(board,S)),
    lists:foldl(fun(Id,Acc) -> learned(element(1,maps:get(Id,Board)),Acc) end,S#{board := Board},New).
board_context(S) -> #{session => maps:get(session,S),invitation => maps:get(invitation,S)}.
%% Answers the open requests for a Device and privilege with signed entries
%% (decline or granted), so they close on every copy for good.
answer(How,Device,Wire,#{id := Id}=S) ->
    Refs = ba_request_board:open_ids(maps:get(board,S),held_all(S),Device,Wire),
    Entries = [ba_request_board:How(maps:get(session,S),Id,Ref,Device,Wire,maps:get(private,S)) || Ref <- Refs],
    lists:foldl(fun(E,Acc) -> {_,Next} = post(E,Acc),Next end,S,Entries).
%% A board entry this Device wrote: kept, and gossiped as its record.
post({Id,Packet},S) ->
    {_,Board} = ba_request_board:merge(#{Id => Packet},board_context(S),maps:get(board,S)),
    Next = S#{board := Board},
    ba_gossip:observe(session,<<"board:",Id/binary>>,#{<<"entry">> => Packet}),
    case ba_session:contacts(Next) of
        [] -> {{error,grant_holder_unavailable},Next};
        _ -> {ok,Next}
    end.
%% A newly learned entry. Everyone sees a request in chat; a grant holder
%% decides it by its own answer for such requests: Always gives the privilege,
%% No declines (a signed entry, so other copies close too), Ask leaves it open.
learned(#{<<"kind">> := <<"request">>,<<"device">> := Device,<<"privilege">> := Wire},S) ->
    chat({privilege_requested,Device,Wire}),
    case holds(grant,S) of
        false -> S;
        true ->
            Answer = case Wire=:=wire(on_air) of true -> on_air_requests;false -> moderator_requests end,
            case ba_requests:approve(Answer,Device) of
                ok -> {_,Next} = change_in(true,Device,Wire,S),Next;
                {error,waiting_for_approval} -> S;
                {error,_} -> answer(decline,Device,Wire,S)
            end
    end;
learned(_,S) -> S.
chat(Event) -> case ba_session_scope:whereis(ba_chat) of undefined -> ok;Chat -> Chat ! Event,ok end.
