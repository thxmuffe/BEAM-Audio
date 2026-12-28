%% A Device holds privileges; there are no roles (PLAN 4d). Privileges are
%% conventions Devices keep, not checked by others; the invitation is the
%% boundary. Everything goes by gossip, one way, and everyone sees it:
%%
%%   wish:<privilege>       X would like it (X's promise about itself)
%%   privilege:<privilege>  a grant holder's answer about X: held or not
%%   privileges             what X holds (X's promise about itself)
%%
%% A grant holder that hears a wish answers by its own setting (Always, Ask,
%% No), now or later. X follows the newest answer about itself and promises
%% what it holds. Nobody waits for anybody: a wish stays open until answered.
%%
%% The functions on a state map run inside this Device's Session process
%% (swarm_session), which owns `held`, this Device's privileges.
-module(swarm_privileges).
-behaviour(swarm_gossip_owners).
-export([gossip_topic/1,gossip_event/1,gossip_handled/1]).
-export([wire/1,parse/1,saved/1,names/1,valid/1,has/2,promised/0,promised/1,holders/1,creator/0]).
-export([request/1,give/2,take/2,decline/2,set/2]).
-export([holds/2,grant_holders/1,request_in/2,decline_in/3,change_in/4,set_in/3,
         promise_held/1,open_requests/1,wished/4,answered/2,wish_answered/3]).

-type privilege() :: grant | on_air | ban.
-spec wire(privilege()) -> binary().
%% On the wire a privilege is its name: grant, on_air, ban.
wire(Privilege) when Privilege=:=grant;Privilege=:=on_air;Privilege=:=ban -> atom_to_binary(Privilege).
%% A name from the Device API, checked.
parse(Name) when Name=:= <<"grant">>;Name=:= <<"on_air">>;Name=:= <<"ban">> -> Name.
%% This Device's own saved privileges: only the ones that exist.
saved(Wires) -> lists:usort([W || W <- Wires,lists:member(W,known())]).
names(Wires) -> lists:sort(Wires).

%% A sorted list of distinct privilege wire constants.
valid(Wires) ->
    is_list(Wires) andalso lists:usort(Wires)=:=Wires andalso
        lists:all(fun(W) -> lists:member(W,known()) end,Wires).
-spec has(privilege(),[binary()]) -> boolean().
has(Privilege,Wires) -> lists:member(wire(Privilege),Wires).

%% What every Device promises it holds: #{Device => Wires}, from gossip.
promised() -> maps:map(fun(_,#{<<"held">> := Held}) -> Held end,swarm_gossip:values(<<"privileges">>)).
promised(Device) -> maps:get(Device,promised(),[]).
-spec holders(privilege()) -> [binary()].
holders(Privilege) -> [D || {D,Held} <- maps:to_list(promised()),has(Privilege,Held)].

%% Creating a Session is the one grant nobody gives.
creator() -> lists:sort(maps:keys(maps:get(rights,swarm_device_config:resources()))).
%% Validate records independently of the local application. A relay must
%% understand the existing wire vocabulary even if it cannot use a right.
known() -> [wire(grant),wire(on_air),wire(ban)].

%% ---- Asked of this Device's Session process ---------------------------------------------
request(Wire) -> call({request_privilege,Wire}).
give(Device,Wire) -> call({change,true,Device,Wire}).
take(Device,Wire) -> call({change,false,Device,Wire}).
decline(Device,Wire) -> call({decline,Device,Wire}).
%% Sets a Device's privileges to exactly those listed.
set(Device,Wires) -> call({grant,Device,Wires}).
call(Request) -> gen_server:call(swarm_session_scope:ref(swarm_session),Request).

%% ---- Inside the Session process -----------------------------------------------------------
-spec holds(privilege(),map()) -> boolean().
holds(Privilege,#{state := authorized,held := Held}) -> has(Privilege,Held);
holds(_,_) -> false.
%% Grant holders: those that promise grant, and this Device by what it holds.
grant_holders(#{id := Id}=S) ->
    lists:usort([Id || holds(grant,S)]++[D || D <- holders(grant),D=/=Id]).

%% A grant holder's own wish needs no one else; anyone else wishes aloud.
request_in(Wire,#{id := Id}=S) ->
    case holds(grant,S) of
        true -> {ok,set_held(Wire,true,S)};
        false ->
            swarm_gossip:promise(<<"wish:",Wire/binary>>,#{}),
            chat({privilege_requested,Id,Wire}),
            {ok,S}
    end.
%% Declining answers an open wish with "not held".
decline_in(Device,Wire,S) ->
    case holds(grant,S) of
        true -> answer(Device,Wire,false),{ok,S};
        false -> {{error,grant_required},S}
    end.
%% A grant holder gives or takes a privilege by answering about the Device;
%% any Device may give up its own.
change_in(Held,Device,Wire,#{id := Id}=S) ->
    case {Device=:=Id,holds(grant,S)} of
        {true,Grant} when Grant;not Held -> {ok,set_held(Wire,Held,S)};
        {false,true} ->
            case swarm_hex:valid(Device,64) of
                true -> answer(Device,Wire,Held),{ok,S};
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
answer(Device,Wire,Held) ->
    Choice=#{<<"held">> => Held},
    Value=case swarm_gossip:newest(Device,<<"wish:",Wire/binary>>) of
        #{revision := Asked} -> Choice#{<<"wish_revision">> => Asked};
        undefined -> Choice
    end,
    swarm_gossip:observe(Device,<<"privilege:",Wire/binary>>,Value).

%% This Device's own privileges: changed, promised and saved.
set_held(Wire,Held,#{held := Old}=S) ->
    New = case Held of true -> lists:usort([Wire|Old]);false -> lists:delete(Wire,Old) end,
    case New=:=Old of
        true -> S;
        false -> swarm_session:changed(promise_held(S#{held := New}))
    end.
%% Only a Device that holds, or held, a privilege promises: the many with none
%% make no record. Giving up the last one is promised, replacing the old one.
promise_held(#{id := Id,held := Held}=S) ->
    case Held=/=[] orelse maps:is_key(Id,swarm_gossip:values(<<"privileges">>)) of
        true -> swarm_gossip:promise(<<"privileges">>,#{<<"held">> => Held});
        false -> ok
    end,S.

%% ---- Gossip records (swarm_gossip_owners), on the Session lane --------------------------------
%% The privileges this Device holds (PLAN 4d): a promise nobody checks.
gossip_topic(<<"privileges">>) -> {privileges,promise,infinity,fun held/1};
%% This Device would like a privilege. A grant holder answers; the wish stands
%% until answered or asked again.
gossip_topic(<<"wish:",Wire/binary>>) ->
    true=valid([Wire]),{wish,open_request,infinity,fun(V) when V=:=#{} -> ok end};
%% A grant holder's answer about one Device: held (given) or not (declined or
%% taken back). The Device follows the newest answer from any author.
gossip_topic(<<"privilege:",Wire/binary>>) ->
    true=valid([Wire]),{privilege,ruling,infinity,fun ruling/1};
gossip_topic(_) -> undefined.

held(#{<<"held">> := Held}=V) when map_size(V)=:=1 -> true=valid(Held),ok.
ruling(#{<<"held">> := Held}=V) when map_size(V)=:=1,is_boolean(Held) -> ok;
ruling(#{<<"held">> := Held,<<"wish_revision">> := Rev}=V)
        when map_size(V)=:=2,is_boolean(Held) -> true=swarm_json:count(Rev) andalso Rev>0,ok.

gossip_event({offered,#{topic := <<"wish:",Wire/binary>>,author := Device,revision := Rev},From}) ->
    session({privilege_wish,From,Device,Wire,Rev});
gossip_event({delivered,#{topic := <<"privileges">>}}) -> session(gossip_changed);
gossip_event({delivered,#{topic := <<"privilege:",Wire/binary>>}}) -> session({answered,Wire});
%% The published open wishes come from these records, this Device's own included.
gossip_event({stored,#{topic := <<"wish:",_/binary>>}}) -> session(wishes_changed);
gossip_event({stored,#{topic := <<"privilege:",_/binary>>}}) -> session(wishes_changed);
gossip_event(_) -> ok.
session(Event) -> gen_server:cast(swarm_session_scope:ref(swarm_session),Event).

gossip_handled(#{topic := <<"wish:",Wire/binary>>,author := Device,revision := Asked}) -> wish_answered(Device,Wire,Asked);
gossip_handled(_) -> false.

%% ---- From gossip --------------------------------------------------------------------------
%% Another Device's wish: everyone shows it. A grant holder (first argument)
%% decides by its own answer for such wishes: Always gives, No declines, Ask
%% leaves it open for this Device's user.
wished(true,Device,Wire,S) ->
    chat({privilege_requested,Device,Wire}),
    Policies=maps:get(rights,swarm_device_config:resources()),
    case maps:is_key(Wire,Policies) andalso open(Device,Wire,S) andalso
         swarm_requests:approve(maps:get(Wire,Policies),Device) of
        false -> S;
        ok -> {_,Next} = change_in(true,Device,Wire,S),Next;
        {error,waiting_for_approval} -> S;
        {error,_} -> answer(Device,Wire,false),S
    end;
wished(false,Device,Wire,S) -> chat({privilege_requested,Device,Wire}),S.

%% An answer about this Device: it follows the newest, from any author.
answered(Wire,#{id := Id}=S) ->
    case swarm_gossip:newest(Id,<<"privilege:",Wire/binary>>) of
        #{value := #{<<"held">> := Held}} ->
            %% Taken or declined, and not asked for again since.
            case maps:find(Wire,maps:get(revoked,swarm_device_config:resources())) of
                {ok,Stop} when not Held -> case open(Id,Wire,S) of false -> Stop();true -> ok end;
                _ -> ok
            end,
            set_held(Wire,Held,S);
        undefined -> S
    end.

%% Open wishes, #{Device => [Wire]}: wished, not held, and not answered since.
open_requests(S) ->
    Open = [{D,W} || W <- known(),#{subject := D} <- swarm_gossip:records(<<"wish:",W/binary>>),open(D,W,S)],
    maps:map(fun(_,Wires) -> names(Wires) end,
        lists:foldl(fun({D,W},Acc) -> Acc#{D => [W|maps:get(D,Acc,[])]} end,#{},Open)).
open(Device,Wire,#{id := Id,held := Held}) ->
    HeldBy = case Device of Id -> Held;_ -> promised(Device) end,
    case {lists:member(Wire,HeldBy),swarm_gossip:newest(Device,<<"wish:",Wire/binary>>)} of
        {false,#{revision := Asked}} -> not wish_answered(Device,Wire,Asked);
        _ -> false
    end.
wish_answered(Device,Wire,Asked) ->
    lists:any(fun(#{value := Value}) -> maps:get(<<"wish_revision">>,Value,0)>=Asked end,
        swarm_gossip:about(Device,<<"privilege:",Wire/binary>>)).

chat(Event) -> case swarm_session_scope:whereis(swarm_chat) of undefined -> ok;Chat -> Chat ! Event,ok end.
