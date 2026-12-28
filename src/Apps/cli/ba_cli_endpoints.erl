%% beamaudio speaker | microphone: every one in the Session, a row per channel.
-module(ba_cli_endpoints).
-export([run/2,render/2]).

-define(COLUMNS,[{"State",<<"state">>,""},{"Volume",<<"volume_pct">>,"%"},{"Level",<<"level_db">>," dB"},
                 {"Measured level",<<"measured_level_db">>," dB"},{"Measured offset",<<"measured_offset_ms">>," ms"},
                 {"Applied offset",<<"applied_offset_ms">>," ms"},{"Last rounds",<<"history">>," ms"},{"Delay (OS)",<<"delay_ms">>," ms"},{"Location",<<"location">>,""}]).

%% Kind: speakers or microphones. --devicename asks through that Device, as `list` does.
run(Kind,A) ->
    case swarm_cli:list_origin(A) of
        none -> swarm_cli:fail(1,<<"No local Devices are running.">>);
        Name ->
            #{<<"result">> := #{<<"devices">> := All}}=swarm_cli:request(Name,#{<<"method">> => <<"audio_endpoints">>}),
            Devices=case maps:find(select,A) of
                {ok,Re} -> [D || #{<<"name">> := N}=D <- All,swarm_cli:selected(Re,N)];
                error -> All
            end,
            case maps:get(json,A,false) of
                true -> swarm_cli:emit(rows(Kind,Devices)++missing(Devices));
                false -> io:put_chars(render(Kind,Devices))
            end
    end.

rows(Kind,Devices) ->
    [Row#{<<"label">> => label(Device,Row,Rows),<<"device">> => Device,<<"device_id">> => Id}
     || #{<<"name">> := Device,<<"id">> := Id,<<"endpoints">> := #{Kind := Rows}} <- Devices,Row <- Rows].
missing(Devices) ->
    [#{<<"device">> => N,<<"device_id">> => Id,<<"error">> => E} || #{<<"name">> := N,<<"id">> := Id,<<"error">> := E} <- Devices,E=/=null].

%% Kitchen.L, or Kitchen.Headphones.L where the Device has more than its own one.
label(Device,#{<<"name">> := Name,<<"channel">> := Channel}=Row,All) ->
    Only=length(lists:usort([N || #{<<"name">> := N} <- All]))=:=1 andalso maps:get(<<"onboard">>,Row,null)=/=false,
    unicode:characters_to_binary(lists:join(".",[P || P <- [short(Device)]++[Name || not Only]++[Channel],string:length(P)>0])).

%% As the Monitor names it: a given name, else the model.
short(Device) -> element(1,ba_cli_monitor_view:device_label(Device)).

render(Kind,Devices) ->
    Head=[case Kind of <<"speakers">> -> "Speaker";_ -> "Microphone" end,"ID"|[T || {T,_,_} <- ?COLUMNS]],
    Lines=[[ba_cli_monitor_view:safe(maps:get(<<"label">>,R)),id(R)|[cell(maps:get(K,R,null),Unit) || {_,K,Unit} <- ?COLUMNS]]
           || R <- rows(Kind,Devices)],
    Widths=[lists:max([string:length(C) || C <- Column]) || Column <- columns([Head|Lines])],
    [[[string:trim(lists:join("  ",[string:pad(C,W) || {C,W} <- lists:zip(Line,Widths)]),trailing),"\n"] || Line <- [Head|Lines]],
     [["No answer from ",short(N)," ",id(R),": ",string:replace(E,"_"," ",all),"\n"] || #{<<"device">> := N,<<"error">> := E}=R <- missing(Devices)]].
%% Two Devices can have the same name.
id(#{<<"device_id">> := Id}) -> string:slice(Id,0,8).
columns([[]|_]) -> [];
columns(Lines) -> [[hd(L) || L <- Lines]|columns([tl(L) || L <- Lines])].

cell(null,_) -> "-";
cell([],_) -> "-";
cell([_|_]=History,Unit) ->
    All=[Ms || [_,Ms,_] <- History],
    io_lib:format("~b: ~p to ~p~s",[length(All),lists:min(All),lists:max(All),Unit]);
cell(V,Unit) when is_number(V) -> [io_lib:format("~p",[V]),Unit];
cell(V,_) -> string:replace(ba_cli_monitor_view:safe(V),"_"," ",all).
