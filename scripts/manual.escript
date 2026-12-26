#!/usr/bin/env escript
%% Build one searchable manual per checkout. No settings, logs or function bodies.
-mode(compile).
main([Root]) ->
    Text=manual(Root),
    Out="builds/intermediates/manual.hrl",
    ok=filelib:ensure_dir(Out),
    Data=iolist_to_binary(["-define(MANUAL, <<\"",base64:encode(zlib:gzip(Text)),"\">>).\n"]),
    case file:read_file(Out) of
        {ok,Data} -> ok;
        _ -> Temp=Out++os:getpid(),ok=file:write_file(Temp,Data),ok=file:rename(Temp,Out)
    end;
main([Root,"--text"]) ->
    ok=io:setopts(standard_io,[{encoding,unicode}]),
    ok=io:put_chars(manual(Root)).

manual(Root) ->
    ok=file:set_cwd(Root),
    Files=lists:sort(lists:append([filelib:fold_files(D,"\\.(erl|swift|cpp|h|mjs|js|py|c|m|kt)$",true,
        fun(F,A) -> case lists:suffix(".min.js",F) orelse lists:any(fun(P) -> lists:member(string:lowercase(P),["old-stuff","test","tests",".build","builds","node_modules","vendor"]) end,filename:split(F)) of
            true -> A; false -> [F|A] end end,[]) || D <- ["src","native/audio_engine","services/reception/src"], filelib:is_dir(D)])),
    unicode:characters_to_binary([index(F) || F <- Files]).

index(F) ->
    {ok,B}=file:read_file(F),
    Lines=list_to_tuple(binary:split(B,<<"\n">>,[global])),
    Intro=lists:takewhile(fun comment/1,tuple_to_list(Lines)),
    [[F," ",clean(Intro),"\n"],case filename:extension(F) of
        ".erl" -> erlang_index(F,Lines);
        _ -> [signature(F,N,Lines) || N <- lists:seq(1,tuple_size(Lines))]
    end].

comment(<<"%",_/binary>>) -> true;
comment(<<"//",_/binary>>) -> true;
comment(<<"# ",_/binary>>) -> true;
comment(_) -> false.
clean(L) -> string:slice(string:join([string:trim(unicode:characters_to_list(X),both,"%/# \t\r") || X <- L]," "),0,420).
doc(N,L) when N>1 ->
    Above=[string:trim(element(I,L)) || I <- lists:seq(N-1,max(1,N-6),-1)],
    clean(lists:reverse(lists:takewhile(fun comment/1,Above)));
doc(_,_) -> "".

erlang_index(F,L) ->
    {ok,Forms}=epp:parse_file(F,[],[]),
    Exports=lists:append([Es || {attribute,_,export,Es} <- Forms]),
    Specs=maps:from_list([{Key,{N,string:trim(lists:flatten(erl_pp:form(S)))}}
                         || {attribute,N,spec,{Key,_}}=S <- Forms]),
    [begin
        Key={Name,Arity},
        {Line,Spec}=maps:get(Key,Specs,{N,""}),
        Scope=case lists:member(Key,Exports) of true -> "export";false -> "internal" end,
        [F,":",integer_to_list(N)," ",Scope," ",atom_to_list(Name),"/",integer_to_list(Arity)," ",
         string:slice(hd(binary:split(element(N,L),<<"->">>)),0,180)," ",
         string:slice(re:replace(Spec,"\\s+"," ",[global,{return,list}]),0,280)," ",doc(Line,L),calls(Clauses),"\n"]
    end || {function,N,Name,Arity,Clauses} <- Forms].

%% Show what an undocumented helper delegates to without embedding its body.
calls(Clauses) ->
    case lists:sublist(lists:uniq(callees(Clauses)),6) of
        [] -> [];
        Names -> [" calls ",lists:join(", ",Names)]
    end.
callees({call,_,{remote,_,{atom,_,M},{atom,_,F}},Args}) ->
    [[atom_to_list(M),":",atom_to_list(F),"/",integer_to_list(length(Args))]|callees(Args)];
callees({call,_,{atom,_,F},Args}) ->
    [[atom_to_list(F),"/",integer_to_list(length(Args))]|callees(Args)];
callees(T) when is_tuple(T) -> callees(tuple_to_list(T));
callees(L) when is_list(L) -> lists:append([callees(X) || X <- L]);
callees(_) -> [].

%% Platform and UI declarations are best effort. Keep only the signature.
signature(F,N,L) ->
    Line=string:trim(element(N,L)),
    Pattern= <<"^(?!return |throw |if |for |while |guard )(?:(?:export |public |private |static |async |override |final |class |open )*(?:function|func|fun|def) +[A-Za-z_$]|(?:export )?const +[\\w$]+ *= *(?:async *)?\\([^)]*\\) *=>|(?:[\\w:*&<>]+ +)+[\\w:]+\\([^;]*\\) *(?:const *)?\\{)">>,
    case re:run(Line,Pattern,[{capture,none}]) of
        match -> [F,":",integer_to_list(N)," ",string:slice(declaration(F,Line),0,180)," ",doc(N,L),"\n"];
        nomatch -> []
    end.

%% A one-line arrow or Python function can include its implementation.
declaration(F,Line) ->
    Stops=case filename:extension(F) of
        ".py" -> [<<":">>];
        _ -> [<<"=>">>,<<"{">>]
    end,
    hd(binary:split(Line,Stops)).
