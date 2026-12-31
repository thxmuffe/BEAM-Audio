%% Display metadata only: never used for identity, routing or admission.
-module(swarm_device_label).
-export([own/0,local/1,format/3,name/0,os_name/0,display/1,human/1]).
-ifdef(TEST).
-export([family_type/1]).
-endif.
%% This Device's label: the one its capabilities give, or by its identity without a
%% capability publisher (a Device without audio).
own() ->
    local(case swarm_published_state:read(swarm_label_instance) of
        {ok,#{value := Instance}} -> Instance;
        unknown -> swarm_authentication:device_id()
    end).
local(Instance) ->
    Name=display(name()),
    Label=case swarm_settings:app(session_observer,false) of true -> <<"CLI ",Name/binary>>;false -> Name end,
    %% "Web" marks a Device people open in a browser. A native app host that
    %% merely draws the same UI in its own window sets BA_NATIVE_APP=1.
    Origin=case swarm_settings:env("BA_NATIVE_APP") of
        "1" -> <<>>;
        _ -> persistent_term:get({ba_device_web,origin},<<>>)
    end,
    format(Label,Origin,Instance).
format(Name,Origin,Instance) ->
    %% Bound UTF-8 labels to the existing 256-byte capability field.
    Text=unicode:characters_to_list(Name),
    Clean=unicode:characters_to_binary([case C<32 orelse C=:=127 of true -> 32;false -> C end || C <- lists:sublist(Text,48)]),
    Web=case Origin of
        <<"http://127.0.0.1:",Port/binary>> -> <<" | Web | ",Port/binary>>;
        _ -> <<>>
    end,
    Short=binary:part(Instance,0,min(8,byte_size(Instance))),
    <<Clean/binary,Web/binary," | ",Short/binary>>.

%% The name part of the label. A name given to this Device
%% (BA_DEVICE_GIVEN_NAME, such as a lab's "Azure-1") is written in “quotes”, so
%% apps show it; a hardware name (BA_DEVICE_NAME or the host's) stays unquoted,
%% and apps leave it out. A given name cannot contain the parts' separator.
name() ->
    case string:trim(swarm_settings:env("BA_DEVICE_GIVEN_NAME","")) of
        "" -> unicode:characters_to_binary(swarm_settings:env("BA_DEVICE_NAME",os_name()));
        Given -> unicode:characters_to_binary(["“",string:replace(Given,"|","/",all),"”"])
    end.

%% Resolve display metadata at startup; never use a hardware name as identity.
os_name() ->
    case swarm_settings:env("BA_DEVICE_NAME") of
        false -> case swarm_settings:env("BA_PLATFORM") of
            "ios" -> "iPhone"; % iOS has no desktop subprocess/hostname dependency.
            "android" -> "Android"; % Its hostname is always "localhost".
            _ -> cached_desktop_name()
        end;
        Name -> Name
    end.
cached_desktop_name() ->
    case persistent_term:get({?MODULE,desktop_name},undefined) of
        undefined ->
            Name=desktop_name(),
            persistent_term:put({?MODULE,desktop_name},Name),Name;
        Name -> Name
    end.
desktop_name() ->
    Host=case inet:gethostname() of {ok,H} -> H;_ -> "Device" end,
    case os:type() of
        {unix,darwin} -> case string:trim(os:cmd("/usr/sbin/scutil --get ComputerName 2>/dev/null")) of
            [] -> Host;Name -> Name end;
        {win32,_} -> os:getenv("COMPUTERNAME",Host);
        _ -> Host
    end.

%% The one person-facing form of a Device's label (own/0 or local/1):
%% Given name if there is one, else the type and model, the Web marker if
%% present -- the hex instance at the end is identity, not a name, so every
%% place that shows a name to a person calls this instead of the raw label.
human(<<>>) -> {"Device",<<>>};
human(Name) ->
    case binary:split(Name,<<" | ">>,[global]) of
        [Type,Second] ->
            case swarm_hex:valid(Second,byte_size(Second)) andalso byte_size(Second)>=6 of
                true -> {clean(Type),Second};
                false -> {lists:join(" ",[clean(Type),clean(Second)]),<<>>}
            end;
        [Type,Second|Rest] ->
            {Given,Model}=case clean(Second) of
                [16#201C|Chars] when Chars=/=[] ->
                    case lists:reverse(Chars) of
                        [16#201D|Reversed] -> {lists:reverse(Reversed),Type};
                        _ -> {[],Type}
                    end;
                %% An Android hardware name is its model ("Pixel 9").
                _ when Type =:= <<"Android">> -> {[],Second};
                _ -> case string:prefix(Second,<<Type/binary," ">>) of
                    nomatch -> {[],Type};
                    _ -> {[],Second}
                end
            end,
            Parts=[Second|Rest],
            Web=[<<"Web">> || lists:member(<<"Web">>,Parts)],
            Last=lists:last(Parts),
            Instance=case byte_size(Last)>=6 andalso byte_size(Last)=<16 andalso swarm_hex:valid(Last,byte_size(Last)) of
                true -> Last;
                false -> <<>>
            end,
            {lists:join(" ",[clean(P) || P <- [Given,Model]++Web,P=/=[]]),Instance};
        _ -> {clean(Name),<<>>}
    end.
clean(Text) ->
    case unicode:characters_to_list(Text) of
        Chars when is_list(Chars) -> [case C>=32 andalso not (C>=127 andalso C<160) of true -> C;false -> $? end || C <- Chars];
        _ -> "?"
    end.

%% Human-readable type and OS name; the signing key remains the identity.
display(Name) ->
    Type=case swarm_settings:env("BA_PLATFORM") of
        "ios" -> <<"iPhone">>;
        "android" -> <<"Android">>;
        "mac" -> <<"Mac">>;
        "windows" -> windows_type();
        _ -> case os:type() of {unix,darwin} -> <<"Mac">>;{win32,_} -> windows_type();_ -> <<"Linux">> end
    end,
    <<Type/binary," | ",Name/binary>>.

%% A PC's product family ("ThinkPad E14 Gen 3" -> "ThinkPad") reads better than
%% "Windows". Read once per VM from the BIOS description; OEM placeholders fall
%% back to "Windows".
windows_type() ->
    case persistent_term:get({?MODULE,windows_type},undefined) of
        undefined ->
            Type=try family_type(os:cmd("reg query HKLM\\HARDWARE\\DESCRIPTION\\System\\BIOS /v SystemFamily"))
                 catch _:_ -> <<"Windows">> end,
            persistent_term:put({?MODULE,windows_type},Type),Type;
        Type -> Type
    end.
family_type(Output) ->
    case re:run(Output,"SystemFamily\\s+REG_SZ\\s+([A-Za-z][A-Za-z0-9-]{2,23})",[{capture,all_but_first,binary}]) of
        {match,[Word]} ->
            case lists:member(string:lowercase(Word),[<<"default">>,<<"system">>,<<"none">>,<<"not">>,<<"type">>,<<"oem">>,<<"to">>,<<"undefined">>]) of
                true -> <<"Windows">>;
                false -> Word
            end;
        _ -> <<"Windows">>
    end.
