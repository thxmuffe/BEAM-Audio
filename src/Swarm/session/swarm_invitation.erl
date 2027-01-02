%% The invitation link: its format, the Session ID it names and the Reception
%% mailbox derived from it. Keys, join certificates and signatures are in
%% swarm_authentication.
-module(swarm_invitation).
-export([default_reception/0,session_id/2,system_nonce/2,is_system/1,mailbox/1,link/1,parse_invitation/1,urls/1]).
-define(MAILBOX,<<"beamaudio-session-mailbox/v1:">>).
%% The Session ID names its creator: anyone can check it without a registry.
session_id(Creator,Nonce) ->
    true = swarm_hex:valid(Creator,64),true = swarm_hex:valid(Nonce,32),
    binary:part(binary:encode_hex(crypto:hash(sha256,[binary:decode_hex(Creator),binary:decode_hex(Nonce)])),0,32).
%% A system Session's nonce is made from a random seed and its expiry, so a link
%% with another expiry or kind names another, empty Session.
system_nonce(Seed,Expires) ->
    true = swarm_hex:valid(Seed,32),true = is_integer(Expires) andalso Expires>0 andalso Expires<1 bsl 32,
    binary:encode_hex(binary:part(crypto:hash(sha256,[<<"beamaudio-system-session/v1:">>,binary:decode_hex(Seed),<<Expires:32>>]),0,16)).
is_system(Link) ->
    try {_,I}=parse_invitation(Link),is_map_key(<<"expires">>,I) catch _:_ -> false end.
%% Every participant advertises this mailbox; Reception sees it, not the secret.
mailbox(Secret) ->
    true = secret(Secret),
    binary:part(binary:encode_hex(crypto:hash(sha256,[?MAILBOX,Secret])),0,32).
%% The link's secret: 128 bits.
secret(Secret) -> swarm_hex:valid(Secret,32).

%% The shortest link that still identifies the Session and its creator.
%% Raw bytes, base64url: version 6, creator key (32), nonce (16), secret (16),
%% then the Reception addresses separated by newlines, left out when the only
%% one is ?UNWRITTEN. No signature and no name: joiners learn the name from
%% the Session's `session_name` record.
-define(V6,<<"beamaudio://s/">>).
%% Part of the link format, so never changed: a Device's own default must not
%% decide what a link without an address means.
-define(UNWRITTEN,<<"wss://beamaudio.onrender.com/reception">>).
%% Version 7 marks an invitation as remote control: accepting it means accepting
%% to be controlled (AVOIN plan, 2026-12-31). The mark travels with the link
%% itself, not only in text around it, so a Device can tell on its own.
%% Version 8 is a system Session: temporary and shown to nobody. It carries the
%% seed in the nonce's place and, after the secret, its expiry (Unix seconds).
link(#{<<"authority">> := Creator,<<"secret">> := Secret,<<"receptions">> := Receptions}=I) ->
    true = swarm_hex:valid(Secret,32),urls(Receptions),
    {Version,Nonce,Expiry} = case I of
        #{<<"seed">> := Seed,<<"expires">> := Expires} -> {8,Seed,<<Expires:32>>};
        #{<<"nonce">> := N,<<"remote_control">> := true} -> {7,N,<<>>};
        #{<<"nonce">> := N} -> {6,N,<<>>}
    end,
    Tail = case Receptions =:= [?UNWRITTEN] of true -> <<>>;false -> iolist_to_binary(lists:join(<<"\n">>,Receptions)) end,
    Bytes = <<Version,(binary:decode_hex(Creator))/binary,(binary:decode_hex(Nonce))/binary,(binary:decode_hex(Secret))/binary,Expiry/binary,Tail/binary>>,
    <<?V6/binary,(base64:encode(Bytes,#{mode => urlsafe,padding => false}))/binary>>.
%% Where this Device creates new Sessions: ba_device.app.src (default_reception_url).
default_reception() -> swarm_settings:app(default_reception_url,?UNWRITTEN).
parse_invitation(<<"beamaudio://s/",Ticket/binary>>=Link) when byte_size(Link) =< 4096 ->
    <<Version,Creator:32/binary,Slot:16/binary,Secret:16/binary,Rest/binary>> = base64:decode(Ticket,#{mode => urlsafe,padding => false}),
    true = Version>=6 andalso Version=<8,
    {Nonce,Tail,System} = case {Version,Rest} of
        {8,<<Expires:32,After/binary>>} ->
            Seed = binary:encode_hex(Slot),
            {binary:decode_hex(system_nonce(Seed,Expires)),After,#{<<"seed">> => Seed,<<"expires">> => Expires}};
        {V,_} when V<8 -> {Slot,Rest,#{}}
    end,
    Receptions = case Tail of <<>> -> [?UNWRITTEN];_ -> binary:split(Tail,<<"\n">>,[global]) end,
    urls(Receptions),
    [C,N] = [binary:encode_hex(X) || X <- [Creator,Nonce]],
    Body = #{<<"v">> => 1,<<"type">> => <<"invitation">>,<<"session">> => session_id(C,N),<<"authority">> => C,
             <<"nonce">> => N,<<"secret">> => binary:encode_hex(Secret),<<"receptions">> => Receptions,<<"name">> => <<"Session">>,
             <<"remote_control">> => Version=:=7},
    {Link,maps:merge(Body,System)}.
urls(L) ->
    true = is_list(L) andalso length(L) > 0 andalso length(L) =< 4,
    true = lists:usort(L) =:= lists:sort(L),true = lists:all(fun swarm_reception_connection:valid_url/1,L),ok.
