-module(minato_doctest_SUITE).
-moduledoc """
The shell sessions in the documentation, run by OTP's `ct_doctest` through
`proctor_doctest`: every module's `-moduledoc` and `-doc`, and the README and
guides.

`guides/observability.md` is left out: its `minato_traces` module has an
`-include_lib`, which `ct_doctest` cannot compile from a code block. Skips on
OTP 28, which has no `ct_doctest`.
""".

-export([all/0, modules/1, guides/1]).

all() ->
    [modules, guides].

modules(_Config) ->
    proctor_doctest:app(minato).

guides(_Config) ->
    Root = root(),
    Files = [
        filename:join(Root, File)
     || File <- ["README.md" | filelib:wildcard("guides/*.md", Root)],
        File =/= "guides/observability.md"
    ],
    proctor_doctest:files(Files).

root() ->
    case filename:dirname(filename:dirname(?FILE)) of
        Dir when is_list(Dir) -> Dir
    end.
